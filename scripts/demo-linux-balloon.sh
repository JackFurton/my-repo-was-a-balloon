#!/usr/bin/env bash
# Prepare (optional --fetch) and boot a minimal x86_64 Linux vmlinux + BusyBox
# initramfs inside `balloon` with all four VirtIO MMIO v2 devices and --api-sock.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Defaults match src/main.zig and README.md verbatim.
DEFAULT_CMDLINE="console=ttyS0 reboot=k panic=1 pci=off virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"
MAX_IMAGE_BYTES=$((256 * 1024 * 1024))

WORKDIR="${WORKDIR:-${REPO_ROOT}/.balloon-demo}"
BALLOON_BIN="${BALLOON_BIN:-${REPO_ROOT}/zig-out/bin/balloon}"
KERNEL=""
INITRD=""
MEMORY_MIB=256
BALLOON_MIB=0
API_SOCK="/tmp/balloon.sock"
CMDLINE="${DEFAULT_CMDLINE}"
CPUS=""
DISK=""
DISK_RO=0
TAP=""
ENABLE_JAIL=0
DO_FETCH=0

VMLINUX_URL="${VMLINUX_URL:-https://s3.amazonaws.com/spec.ccfc.min/img/quickstart_guide/x86_64/kernels/vmlinux.bin}"
BUSYBOX_URL="${BUSYBOX_URL:-https://www.busybox.net/downloads/binaries/1.35.0-x86_64-linux-musl/busybox}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Prepare or pass an uncompressed x86_64 Linux ELF64 \`vmlinux\` and BusyBox
initramfs, then boot it in \`balloon\` with VirtIO MMIO v2 devices enabled.

Options:
  --fetch                Download a minimal vmlinux and build a BusyBox initramfs into --dir
  --dir <path>           Asset directory for --fetch / defaults (default: ${WORKDIR})
  --kernel <path>        Path to uncompressed x86_64 ELF64 vmlinux
  --initrd <path>        Path to initramfs cpio.gz image
  --balloon-bin <path>   Path to balloon binary (default: ${BALLOON_BIN})
  --memory <MiB>         Guest RAM size in MiB (default: ${MEMORY_MIB})
  --balloon <MiB>        Initial virtio-balloon target in MiB (default: ${BALLOON_MIB})
  --api-sock <path>      UNIX control socket path (default: ${API_SOCK})
  --cmdline <string>     Override kernel command line
  --cpus <N>             Number of guest vCPUs (1..16)
  --disk <path>          Attach raw disk image as virtio-blk (0xd0001000, IRQ 6)
  --disk-ro              Mount --disk read-only
  --tap <ifname>         Attach Linux TAP device as virtio-net (0xd0003000, IRQ 8)
  --jail                 Enable seccomp-bpf syscall allowlist before KVM_RUN
  -h, --help             Show this message

Environment overrides (for --fetch):
  VMLINUX_URL            URL for uncompressed x86_64 vmlinux
  BUSYBOX_URL            URL for static x86_64 busybox binary
  WORKDIR                Same as --dir

Examples:
  # Fetch minimal artifacts and boot immediately:
  $(basename "$0") --fetch

  # Boot your own uncompressed vmlinux + initramfs:
  $(basename "$0") --kernel /path/to/vmlinux --initrd /path/to/initramfs.cpio.gz

Live control (from a second terminal while running):
  echo "status"             | socat - UNIX-CONNECT:${API_SOCK}
  echo "inflate 64"         | socat - UNIX-CONNECT:${API_SOCK}
  echo "deflate 32"         | socat - UNIX-CONNECT:${API_SOCK}
  echo "set 16"             | socat - UNIX-CONNECT:${API_SOCK}
  echo "snapshot vm.snap"   | socat - UNIX-CONNECT:${API_SOCK}
  echo "quit"               | socat - UNIX-CONNECT:${API_SOCK}
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

check_elf64_image() {
    local path="$1"
    local label="$2"
    [[ -f "$path" ]] || die "${label} not found: ${path} (pass --fetch or --${label})"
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
            die "${label} must be an uncompressed little-endian ELF64 vmlinux (got header 0x${hdr}). If you have bzImage/vmlinuz, extract it with scripts/extract-vmlinux."
        fi
    fi
}

fetch_assets() {
    require_cmd cpio
    require_cmd gzip

    mkdir -p "$WORKDIR" "$(dirname "$KERNEL")" "$(dirname "$INITRD")"

    if [[ ! -s "$KERNEL" ]]; then
        require_cmd curl
        echo "[demo] downloading vmlinux from ${VMLINUX_URL}"
        curl -fL --progress-bar -o "${KERNEL}.tmp" "$VMLINUX_URL"
        mv "${KERNEL}.tmp" "$KERNEL"
    else
        echo "[demo] keeping existing kernel: ${KERNEL}"
    fi

    if [[ ! -s "$INITRD" ]]; then
        local stage busybox_cache applet_list applet applet_count=0
        busybox_cache="${WORKDIR}/busybox"
        stage="$(mktemp -d "${WORKDIR}/initrd-stage.XXXXXX")"
        STAGE_DIR="$stage"
        trap '[[ -n "${STAGE_DIR:-}" ]] && rm -rf "$STAGE_DIR"' EXIT

        mkdir -p \
            "${stage}/bin" \
            "${stage}/sbin" \
            "${stage}/usr/bin" \
            "${stage}/usr/sbin" \
            "${stage}/etc" \
            "${stage}/root" \
            "${stage}/proc" \
            "${stage}/sys" \
            "${stage}/dev/pts" \
            "${stage}/dev/shm" \
            "${stage}/tmp"

        if [[ -s "$busybox_cache" ]]; then
            echo "[demo] using cached busybox: ${busybox_cache}"
            cp "$busybox_cache" "${stage}/bin/busybox"
        else
            require_cmd curl
            echo "[demo] downloading static busybox from ${BUSYBOX_URL}"
            curl -fL --progress-bar -o "${stage}/bin/busybox" "$BUSYBOX_URL"
            chmod +x "${stage}/bin/busybox"
            cp "${stage}/bin/busybox" "${busybox_cache}.tmp"
            mv "${busybox_cache}.tmp" "$busybox_cache"
        fi
        chmod +x "${stage}/bin/busybox"

        # Symlink all BusyBox applets into /bin (excluding busybox itself and
        # init so we never overwrite /init). Fall back to a minimal set when
        # cross-building on a host that cannot execute the x86_64 binary.
        if applet_list="$("${stage}/bin/busybox" --list 2>/dev/null)"; then
            while IFS= read -r applet; do
                [[ -z "$applet" || "$applet" == "busybox" || "$applet" == "init" ]] && continue
                ln -sf busybox "${stage}/bin/${applet}"
                applet_count=$((applet_count + 1))
            done <<< "$applet_list"
            echo "[demo] symlinked ${applet_count} busybox applets into /bin"
        else
            echo "[demo] warning: cannot execute busybox on host; symlinking minimal applet set"
            for applet in sh ash ls cat echo dd rm mount umount mkdir mknod chmod hostname ps free top dmesg grep awk sed head tail wc uname poweroff reboot sleep setsid cttyhack; do
                ln -sf busybox "${stage}/bin/${applet}"
            done
        fi

        # Basic /etc files so whoami, id, ls -l, vi, ps, and top behave cleanly.
        cat > "${stage}/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
nobody:x:65534:65534:nobody:/:/bin/false
EOF
        cat > "${stage}/etc/group" <<'EOF'
root:x:0:
nogroup:x:65534:
EOF
        printf 'balloon\n' > "${stage}/etc/hostname"
        cat > "${stage}/etc/hosts" <<'EOF'
127.0.0.1 localhost balloon
::1       localhost balloon
EOF
        printf 'nameserver 1.1.1.1\n' > "${stage}/etc/resolv.conf"

        cat > "${stage}/init" <<'INIT_EOF'
#!/bin/sh
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
export TERM=xterm-256color
export PS1='root@balloon:\w # '

mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
# Avoid 2>/dev/null before /dev/null is guaranteed to be a char device.
mount -t devtmpfs devtmpfs /dev || true

if [ ! -c /dev/null ]; then
    rm -f /dev/null
    mknod -m 666 /dev/null c 1 3 || true
fi
if [ ! -c /dev/ttyS0 ]; then
    rm -f /dev/ttyS0
    mknod -m 660 /dev/ttyS0 c 4 64 || true
fi

mkdir -p /dev/pts /dev/shm /tmp /root /etc
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /dev/shm 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
chmod 1777 /dev/shm /tmp 2>/dev/null || true

hostname -F /etc/hostname 2>/dev/null || hostname balloon 2>/dev/null || true
cd /root 2>/dev/null || true

echo ""
echo "=== balloon Linux demo ==="
uname -a
free -m
echo "Try: free -m, top, ps, dmesg, ls /sys/bus/virtio/devices, nproc, vi, ip addr"
echo "Host balloon: \`inflate 64\` / \`deflate 32\` over --api-sock, then re-run \`free -m\`."
echo "Exit: poweroff -f (guest) or Ctrl-A x (balloon)."
echo ""

if [ -x /bin/cttyhack ]; then
    if [ "$$" -eq 1 ]; then
        # Running as PID 1: do not use `setsid` (BusyBox setsid forks for a
        # session leader and the exiting parent would panic the kernel).
        exec /bin/cttyhack /bin/sh
    fi
    exec setsid /bin/cttyhack /bin/sh
fi
exec /bin/sh
INIT_EOF
        chmod +x "${stage}/init"

        echo "[demo] packing initramfs: ${INITRD}"
        (
            cd "$stage"
            find . -print0 | cpio --null -ov --format=newc 2>/dev/null | gzip -9 > "${INITRD}.tmp"
        )
        mv "${INITRD}.tmp" "$INITRD"
        rm -rf "$stage"
        STAGE_DIR=""
        trap - EXIT
    else
        echo "[demo] keeping existing initrd: ${INITRD}"
    fi
}

while (( $# > 0 )); do
    case "$1" in
        --fetch)
            DO_FETCH=1
            shift
            ;;
        --dir)
            [[ $# -ge 2 ]] || die "--dir requires a value"
            WORKDIR="$2"
            shift 2
            ;;
        --kernel)
            [[ $# -ge 2 ]] || die "--kernel requires a value"
            KERNEL="$2"
            shift 2
            ;;
        --initrd)
            [[ $# -ge 2 ]] || die "--initrd requires a value"
            INITRD="$2"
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
        --balloon)
            [[ $# -ge 2 ]] || die "--balloon requires a value"
            BALLOON_MIB="$2"
            shift 2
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
        --cpus)
            [[ $# -ge 2 ]] || die "--cpus requires a value"
            CPUS="$2"
            shift 2
            ;;
        --disk)
            [[ $# -ge 2 ]] || die "--disk requires a value"
            DISK="$2"
            shift 2
            ;;
        --disk-ro)
            DISK_RO=1
            shift
            ;;
        --tap)
            [[ $# -ge 2 ]] || die "--tap requires a value"
            TAP="$2"
            shift 2
            ;;
        --jail)
            ENABLE_JAIL=1
            shift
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

KERNEL="${KERNEL:-${WORKDIR}/vmlinux}"
INITRD="${INITRD:-${WORKDIR}/initramfs.cpio.gz}"

if (( DO_FETCH )); then
    fetch_assets
fi

# Validate inputs and host KVM access before launching.
[[ -x "$BALLOON_BIN" ]] || die "balloon binary not found or not executable: ${BALLOON_BIN} (run \`zig build\` first)"
check_elf64_image "$KERNEL" "kernel"
[[ -f "$INITRD" ]] || die "initrd not found: ${INITRD} (pass --fetch or --initrd)"
[[ -e /dev/kvm ]] || die "/dev/kvm not found. Is KVM / nested virtualization enabled?"
if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    die "permission denied on /dev/kvm. Run \`sudo usermod -aG kvm \$USER\` (then re-login or \`newgrp kvm\`)."
fi

ARGS=(
    --kernel "$KERNEL"
    --initrd "$INITRD"
    --memory "$MEMORY_MIB"
    --balloon "$BALLOON_MIB"
    --api-sock "$API_SOCK"
    --cmdline "$CMDLINE"
)

if [[ -n "$CPUS" ]]; then
    ARGS+=(--cpus "$CPUS")
fi
if [[ -n "$DISK" ]]; then
    [[ -f "$DISK" ]] || die "disk image not found: ${DISK}"
    ARGS+=(--disk "$DISK")
    if (( DISK_RO )); then
        ARGS+=(--disk-ro)
    fi
fi
if [[ -n "$TAP" ]]; then
    ARGS+=(--tap "$TAP")
fi
if (( ENABLE_JAIL )); then
    ARGS+=(--jail)
fi

echo "[demo] control socket: ${API_SOCK}"
echo "[demo] launching: ${BALLOON_BIN} ${ARGS[*]}"
exec "$BALLOON_BIN" "${ARGS[@]}"
