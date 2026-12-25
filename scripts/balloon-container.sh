#!/usr/bin/env bash
# Container Mode for `balloon`: convert any Docker/Podman image or local rootfs
# tarball into a bootable ext4 disk (rootless via fakeroot + mke2fs -d) and run
# it inside an isolated `balloon` microVM.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Defaults match src/main.zig, scripts/make-alpine-rootfs.sh, and scripts/setup-net.sh verbatim.
VIRTIO_MMIO_CMDLINE="virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"
MAX_IMAGE_BYTES=$((256 * 1024 * 1024))

WORKDIR="${WORKDIR:-${REPO_ROOT}/.balloon-demo}"
BALLOON_BIN="${BALLOON_BIN:-${REPO_ROOT}/zig-out/bin/balloon}"
KERNEL="${KERNEL:-}"
CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-}"

MEMORY_MIB=256
CPUS=2
SIZE_MB=512
TAP=""
BALLOON_MIB=""
API_SOCK=""
SAVE_SNAPSHOT_V2=""
TAR_PATH=""
OUT=""
DISK_RO=0
ENABLE_JAIL=1
FORCE=0

GUEST_IP="${GUEST_IP:-172.16.0.2}"
GUEST_CIDR="${GUEST_CIDR:-30}"
GUEST_NETMASK="${GUEST_NETMASK:-255.255.255.252}"
HOST_IP="${HOST_IP:-172.16.0.1}"
DNS_SERVER="${DNS_SERVER:-1.1.1.1}"

SUBCMD=""
IMAGE=""
declare -a GUEST_CMD=()

STAGE_DIR=""
IMG_TMP=""
EXPORT_TAR=""
CMD_TMP=""
CONTAINER_ID=""
RUNTIME_IN_USE=""

cleanup() {
    if [[ -n "$CONTAINER_ID" && -n "$RUNTIME_IN_USE" ]]; then
        "$RUNTIME_IN_USE" rm -f "$CONTAINER_ID" >/dev/null 2>&1 || true
    fi
    if [[ -n "$EXPORT_TAR" && -f "$EXPORT_TAR" ]]; then
        rm -f "$EXPORT_TAR"
    fi
    if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
        rm -rf "$STAGE_DIR"
    fi
    if [[ -n "$IMG_TMP" && -f "$IMG_TMP" ]]; then
        rm -f "$IMG_TMP"
    fi
    if [[ -n "$CMD_TMP" && -f "$CMD_TMP" ]]; then
        rm -f "$CMD_TMP"
    fi
}
trap cleanup EXIT

usage() {
    cat <<EOF
Usage:
  $(basename "$0") run <image> [options] [-- <cmd...>]
  $(basename "$0") run --tar <rootfs.tar> [options] [-- <cmd...>]
  $(basename "$0") build <image> [options] [-- <cmd...>]
  $(basename "$0") build --tar <rootfs.tar> [options] [-- <cmd...>]

Turn any OCI container image (via docker/podman) or local rootfs tarball into a
bootable ext4 image without requiring root on the host, and run it inside an
isolated \`balloon\` microVM (seccomp-bpf --jail enabled by default).

Subcommands:
  run                      Build (if uncached) and boot the microVM (press Ctrl-A x to exit)
  build                    Only build the cached ext4 image without booting

Options:
  --tar <rootfs.tar>       Use a local rootfs tarball (skip docker/podman; works offline)
  --out <path>             Output ext4 image path (default: <dir>/containers/<slug>.ext4)
  --dir <path>             Working directory for cache/defaults (default: .balloon-demo)
  --size-mb <MiB>          ext4 image size in MiB (default: ${SIZE_MB})
  --memory <MiB>           Guest RAM size in MiB (default: ${MEMORY_MIB})
  --cpus <N>               Number of guest vCPUs, 1..16 (default: ${CPUS})
  --tap <ifname>           Attach Linux TAP device as virtio-net (0xd0003000, IRQ 8)
  --balloon <MiB>          Initial virtio-balloon inflate target in MiB
  --disk-ro                Attach disk read-only and boot with \`ro\`
  --no-jail                Disable seccomp-bpf syscall allowlist (jail is ON by default)
  --force                  Rebuild ext4 image even if cached image already exists
  --kernel <path>          Uncompressed x86_64 ELF64 vmlinux (default: <dir>/vmlinux)
  --balloon-bin <path>     Path to balloon binary (default: ${BALLOON_BIN})
  --api-sock <path>        UNIX control socket path (status, inflate, deflate, snapshot-v2, quit)
  --save-snapshot-v2 <p>   Save sparse BLNSNAP2 snapshot on VM exit
  -h, --help               Show this message

Environment overrides:
  CONTAINER_RUNTIME        Force container CLI (\`docker\` or \`podman\`)
  WORKDIR                  Same as --dir
  KERNEL                   Same as --kernel
  BALLOON_BIN              Same as --balloon-bin
  GUEST_IP                 Guest IPv4 for eth0 when TAP is attached (default: ${GUEST_IP})
  GUEST_CIDR               Guest IPv4 prefix length (default: ${GUEST_CIDR})
  GUEST_NETMASK            Guest IPv4 netmask for ifconfig fallback (default: ${GUEST_NETMASK})
  HOST_IP                  Gateway IPv4 for eth0 (default: ${HOST_IP})
  DNS_SERVER               Nameserver written to /etc/resolv.conf (default: ${DNS_SERVER})

Examples:
  # Interactive shell inside an isolated Alpine microVM:
  $(basename "$0") run alpine:latest

  # One-shot command (prints exit code and powers off via reboot=k):
  $(basename "$0") run alpine:latest -- uname -a

  # Pre-build/cache an image without booting:
  $(basename "$0") build python:3.12-alpine

  # Boot with host TAP networking (after \`sudo ./scripts/setup-net.sh up\`):
  $(basename "$0") run --tap tap0 alpine:latest -- ping -c 2 172.16.0.1

  # Offline build from a local rootfs tarball:
  $(basename "$0") build --tar ./rootfs.tar --size-mb 16 --out /tmp/container.ext4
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

validate_nonneg_int() {
    local val="$1"
    local label="$2"
    [[ "$val" =~ ^[0-9]+$ ]] || die "${label} must be a non-negative integer (got: ${val})"
}

slugify() {
    local raw="$1"
    local slug
    slug="$(printf '%s' "$raw" | sed -E 's/[^a-zA-Z0-9._-]+/_/g; s/_+/_/g; s/^_+//; s/_+$//')"
    [[ -n "$slug" ]] || slug="container"
    printf '%s' "$slug"
}

shell_quote_cmd() {
    local first=1 arg escaped
    for arg in "$@"; do
        escaped="$(printf '%s' "$arg" | sed "s/'/'\\\\''/g")"
        if (( first )); then
            printf "'%s'" "$escaped"
            first=0
        else
            printf " '%s'" "$escaped"
        fi
    done
    printf '\n'
}

find_e2fs_tool() {
    local tool="$1"
    local candidate
    if candidate="$(command -v "$tool" 2>/dev/null)"; then
        echo "$candidate"
        return 0
    fi
    for candidate in "/sbin/${tool}" "/usr/sbin/${tool}"; do
        if [[ -x "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

require_mke2fs() {
    local mke2fs_bin
    if ! mke2fs_bin="$(find_e2fs_tool mke2fs)"; then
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

detect_runtime() {
    if [[ -n "$CONTAINER_RUNTIME" ]]; then
        command -v "$CONTAINER_RUNTIME" >/dev/null 2>&1 || die "CONTAINER_RUNTIME not found: ${CONTAINER_RUNTIME}"
        echo "$CONTAINER_RUNTIME"
        return 0
    fi
    if command -v docker >/dev/null 2>&1; then
        echo "docker"
        return 0
    fi
    if command -v podman >/dev/null 2>&1; then
        echo "podman"
        return 0
    fi
    die "neither docker nor podman found in PATH (pass --tar <rootfs.tar> for offline mode)"
}

export_image_to_tar() {
    local image="$1"
    local dest="$2"
    local runtime
    runtime="$(detect_runtime)"
    RUNTIME_IN_USE="$runtime"

    echo "[container] creating throwaway container from ${image} via ${runtime}"
    CONTAINER_ID="$("$runtime" create "$image")" \
        || die "failed to create container from '${image}' via ${runtime} (is the daemon running? or pass --tar)"

    echo "[container] exporting flat rootfs tarball"
    "$runtime" export -o "$dest" "$CONTAINER_ID" \
        || die "failed to export container ${CONTAINER_ID} via ${runtime}"

    "$runtime" rm -f "$CONTAINER_ID" >/dev/null 2>&1 || true
    CONTAINER_ID=""
    RUNTIME_IN_USE=""
}

write_balloon_init() {
    local root="$1"
    local cmd_text="$2"

    mkdir -p \
        "${root}/sbin" \
        "${root}/etc" \
        "${root}/proc" \
        "${root}/sys" \
        "${root}/dev/pts" \
        "${root}/dev/shm" \
        "${root}/run" \
        "${root}/tmp" \
        "${root}/root"
    chmod 1777 "${root}/tmp" "${root}/dev/shm"

    printf 'balloon\n' > "${root}/etc/hostname"
    rm -f "${root}/etc/resolv.conf"
    printf 'nameserver %s\n' "$DNS_SERVER" > "${root}/etc/resolv.conf"

    if [[ -n "$cmd_text" ]]; then
        printf '%s\n' "$cmd_text" > "${root}/etc/balloon-cmd"
    else
        : > "${root}/etc/balloon-cmd"
    fi
    chmod 0644 "${root}/etc/balloon-cmd"

    cat > "${root}/sbin/balloon-init" <<EOF
#!/bin/sh
# Minimal PID 1 init injected by balloon-container.sh

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export HOME="/root"
export TERM="xterm-256color"

mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true

if ! mount -t devtmpfs devtmpfs /dev 2>/dev/null; then
    mkdir -p /dev
    [ -e /dev/null ] || mknod -m 666 /dev/null c 1 3 2>/dev/null || true
    [ -e /dev/ttyS0 ] || mknod -m 600 /dev/ttyS0 c 4 64 2>/dev/null || true
    [ -e /dev/console ] || mknod -m 600 /dev/console c 5 1 2>/dev/null || true
fi

mkdir -p /dev/pts /dev/shm /tmp /run
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /dev/shm 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
chmod 1777 /tmp /dev/shm 2>/dev/null || true

hostname balloon 2>/dev/null || {
    [ -w /proc/sys/kernel/hostname ] && echo balloon > /proc/sys/kernel/hostname 2>/dev/null || true
}

if [ ! -s /etc/resolv.conf ]; then
    printf 'nameserver ${DNS_SERVER}\n' > /etc/resolv.conf 2>/dev/null || true
fi

if [ -d /sys/class/net/lo ]; then
    if command -v ip >/dev/null 2>&1; then
        ip link set lo up 2>/dev/null || true
    elif command -v ifconfig >/dev/null 2>&1; then
        ifconfig lo 127.0.0.1 up 2>/dev/null || true
    fi
fi

if [ -d /sys/class/net/eth0 ]; then
    if command -v ip >/dev/null 2>&1; then
        ip addr replace ${GUEST_IP}/${GUEST_CIDR} dev eth0 2>/dev/null || true
        ip link set eth0 up 2>/dev/null || true
        ip route replace default via ${HOST_IP} 2>/dev/null || true
    elif command -v ifconfig >/dev/null 2>&1; then
        ifconfig eth0 ${GUEST_IP} netmask ${GUEST_NETMASK} up 2>/dev/null || true
        route add default gw ${HOST_IP} 2>/dev/null || true
    fi
fi

if [ -s /etc/balloon-cmd ]; then
    cmd="\$(cat /etc/balloon-cmd)"
    /bin/sh -c "\$cmd"
    rc=\$?
    echo "[balloon-container] exit=\${rc}"
    sync 2>/dev/null || true
    if command -v reboot >/dev/null 2>&1; then
        reboot -f
    fi
    if [ -w /proc/sysrq-trigger ]; then
        echo b > /proc/sysrq-trigger
    fi
    exit "\$rc"
fi

echo "[balloon-container] ready (press Ctrl-A x to exit)"
if command -v cttyhack >/dev/null 2>&1; then
    exec cttyhack /bin/sh
elif [ -x /bin/cttyhack ]; then
    exec /bin/cttyhack /bin/sh
elif command -v setsid >/dev/null 2>&1 && [ -c /dev/ttyS0 ]; then
    exec setsid -c /bin/sh </dev/ttyS0 >/dev/ttyS0 2>&1
else
    exec /bin/sh
fi
EOF
    chmod 0755 "${root}/sbin/balloon-init"
}

update_balloon_cmd_in_image() {
    local img="$1"
    local cmd_text="$2"
    local debugfs_bin

    if ! debugfs_bin="$(find_e2fs_tool debugfs)"; then
        echo "[container] warning: debugfs not found; cannot update /etc/balloon-cmd in cached image (pass --force to rebuild)" >&2
        return 0
    fi

    CMD_TMP="$(mktemp "${WORKDIR}/balloon-cmd.XXXXXX")"
    if [[ -n "$cmd_text" ]]; then
        printf '%s\n' "$cmd_text" > "$CMD_TMP"
    else
        : > "$CMD_TMP"
    fi

    "$debugfs_bin" -w -R "rm /etc/balloon-cmd" "$img" >/dev/null 2>&1 || true
    "$debugfs_bin" -w -R "write ${CMD_TMP} /etc/balloon-cmd" "$img" >/dev/null
    "$debugfs_bin" -w -R "sif /etc/balloon-cmd mode 0100644" "$img" >/dev/null 2>&1 || true
    rm -f "$CMD_TMP"
    CMD_TMP=""
}

build_ext4_image() {
    local tarball="$1"
    local out="$2"
    local size_mb="$3"
    local cmd_text="$4"

    require_cmd tar
    local mke2fs_bin
    mke2fs_bin="$(require_mke2fs)"

    [[ -f "$tarball" ]] || die "rootfs tarball not found: ${tarball}"

    mkdir -p "$WORKDIR" "$(dirname "$out")"

    STAGE_DIR="$(mktemp -d "${WORKDIR}/container-stage.XXXXXX")"
    IMG_TMP="${out}.tmp.$$"

    if command -v truncate >/dev/null 2>&1; then
        truncate -s "${size_mb}M" "$IMG_TMP"
    else
        require_cmd dd
        dd if=/dev/zero of="$IMG_TMP" bs=1M count="$size_mb" status=none
    fi

    if (( EUID != 0 )) && command -v fakeroot >/dev/null 2>&1; then
        echo "[container] extracting rootfs and building ${size_mb} MiB ext4 image (fakeroot + mke2fs -d)"
        export _BC_TAR="$tarball"
        export _BC_STAGE="$STAGE_DIR"
        export _BC_IMG="$IMG_TMP"
        export _BC_SIZE_MB="$size_mb"
        export _BC_MKE2FS="$mke2fs_bin"
        export _BC_CMD="$cmd_text"
        export GUEST_IP GUEST_CIDR GUEST_NETMASK HOST_IP DNS_SERVER
        local init_fn
        init_fn="$(declare -f write_balloon_init)"
        fakeroot -- bash -euo pipefail -c "
            ${init_fn}
            tar -xpf \"\$_BC_TAR\" -C \"\$_BC_STAGE\" --exclude=\"./dev/*\" --exclude=\"dev/*\"
            write_balloon_init \"\$_BC_STAGE\" \"\$_BC_CMD\"
            \"\$_BC_MKE2FS\" -q -F -t ext4 -L container -E root_owner=0:0 -d \"\$_BC_STAGE\" \"\$_BC_IMG\" \"\${_BC_SIZE_MB}M\"
        "
    else
        echo "[container] extracting rootfs and building ${size_mb} MiB ext4 image (mke2fs -d)"
        tar -xf "$tarball" -C "$STAGE_DIR" --no-same-owner --exclude='./dev/*' --exclude='dev/*'
        write_balloon_init "$STAGE_DIR" "$cmd_text"
        "$mke2fs_bin" -q -F -t ext4 -L container -E root_owner=0:0 -d "$STAGE_DIR" "$IMG_TMP" "${size_mb}M"
    fi

    mv "$IMG_TMP" "$out"
    IMG_TMP=""
    rm -rf "$STAGE_DIR"
    STAGE_DIR=""
    echo "[container] created ${out} (${size_mb} MiB ext4)"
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

boot_container() {
    local disk="$1"
    local kernel="$2"

    [[ -x "$BALLOON_BIN" ]] || die "balloon binary not found or not executable: ${BALLOON_BIN} (run \`zig build\` first)"
    check_elf64_image "$kernel" "kernel"
    [[ -f "$disk" ]] || die "container ext4 image not found: ${disk}"
    [[ -e /dev/kvm ]] || die "/dev/kvm not found. Is KVM / nested virtualization enabled?"
    if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
        die "permission denied on /dev/kvm. Run \`sudo usermod -aG kvm \$USER\` (then re-login or \`newgrp kvm\`)."
    fi

    local root_mode="rw"
    if (( DISK_RO )); then
        root_mode="ro"
    fi

    local cmdline="console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda ${root_mode} rootwait init=/sbin/balloon-init ${VIRTIO_MMIO_CMDLINE}"

    local -a args=(
        --kernel "$kernel"
        --disk "$disk"
        --memory "$MEMORY_MIB"
        --cpus "$CPUS"
    )

    if (( DISK_RO )); then
        args+=(--disk-ro)
    fi
    if [[ -n "$TAP" ]]; then
        args+=(--tap "$TAP")
    fi
    if [[ -n "$BALLOON_MIB" ]]; then
        args+=(--balloon "$BALLOON_MIB")
    fi
    if [[ -n "$API_SOCK" ]]; then
        args+=(--api-sock "$API_SOCK")
    fi
    if [[ -n "$SAVE_SNAPSHOT_V2" ]]; then
        args+=(--save-snapshot-v2 "$SAVE_SNAPSHOT_V2")
    fi
    if (( ENABLE_JAIL )); then
        args+=(--jail)
    fi

    args+=(--cmdline "$cmdline")

    echo "[container] launching: ${BALLOON_BIN} ${args[*]}"
    exec "$BALLOON_BIN" "${args[@]}"
}

# Parse CLI arguments.
while (( $# > 0 )); do
    case "$1" in
        --)
            shift
            GUEST_CMD=("$@")
            break
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --tar)
            [[ $# -ge 2 ]] || die "--tar requires a value"
            TAR_PATH="$2"
            shift 2
            ;;
        --out)
            [[ $# -ge 2 ]] || die "--out requires a value"
            OUT="$2"
            shift 2
            ;;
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
        --balloon)
            [[ $# -ge 2 ]] || die "--balloon requires a value"
            BALLOON_MIB="$2"
            shift 2
            ;;
        --disk-ro)
            DISK_RO=1
            shift
            ;;
        --no-jail)
            ENABLE_JAIL=0
            shift
            ;;
        --force)
            FORCE=1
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
        --api-sock)
            [[ $# -ge 2 ]] || die "--api-sock requires a value"
            API_SOCK="$2"
            shift 2
            ;;
        --save-snapshot-v2)
            [[ $# -ge 2 ]] || die "--save-snapshot-v2 requires a value"
            SAVE_SNAPSHOT_V2="$2"
            shift 2
            ;;
        -*)
            die "unknown option: $1 (try --help)"
            ;;
        run|build)
            if [[ -z "$SUBCMD" ]]; then
                SUBCMD="$1"
            elif [[ -z "$IMAGE" ]]; then
                IMAGE="$1"
            else
                die "unexpected argument: $1 (use -- before container command)"
            fi
            shift
            ;;
        *)
            if [[ -z "$IMAGE" ]]; then
                IMAGE="$1"
            else
                die "unexpected argument: $1 (use -- before container command)"
            fi
            shift
            ;;
    esac
done

[[ -n "$SUBCMD" ]] || { usage >&2; exit 1; }

validate_positive_int "$SIZE_MB" "--size-mb"
validate_positive_int "$MEMORY_MIB" "--memory"
validate_positive_int "$CPUS" "--cpus"
(( 10#$CPUS <= 16 )) || die "--cpus must be between 1 and 16 (got: ${CPUS})"
if [[ -n "$BALLOON_MIB" ]]; then
    validate_nonneg_int "$BALLOON_MIB" "--balloon"
fi

if [[ -z "$IMAGE" && -z "$TAR_PATH" ]]; then
    die "specify an <image> name or --tar <rootfs.tar> (try --help)"
fi

if [[ -n "$TAR_PATH" && ! -f "$TAR_PATH" ]]; then
    die "tarball not found: ${TAR_PATH}"
fi

if [[ -z "$OUT" ]]; then
    if [[ -n "$IMAGE" ]]; then
        SLUG="$(slugify "$IMAGE")"
    else
        TAR_BASE="$(basename "$TAR_PATH")"
        TAR_BASE="${TAR_BASE%.tar.gz}"
        TAR_BASE="${TAR_BASE%.tgz}"
        TAR_BASE="${TAR_BASE%.tar.xz}"
        TAR_BASE="${TAR_BASE%.tar.bz2}"
        TAR_BASE="${TAR_BASE%.tar}"
        SLUG="$(slugify "$TAR_BASE")"
    fi
    OUT="${WORKDIR}/containers/${SLUG}.ext4"
fi

KERNEL="${KERNEL:-${WORKDIR}/vmlinux}"

CMD_TEXT=""
if (( ${#GUEST_CMD[@]} > 0 )); then
    CMD_TEXT="$(shell_quote_cmd "${GUEST_CMD[@]}")"
fi

if [[ ! -f "$OUT" || "$FORCE" -eq 1 ]]; then
    mkdir -p "$WORKDIR"
    SOURCE_TAR="$TAR_PATH"
    if [[ -z "$SOURCE_TAR" ]]; then
        EXPORT_TAR="$(mktemp "${WORKDIR}/container-export.XXXXXX.tar")"
        export_image_to_tar "$IMAGE" "$EXPORT_TAR"
        SOURCE_TAR="$EXPORT_TAR"
    fi

    build_ext4_image "$SOURCE_TAR" "$OUT" "$SIZE_MB" "$CMD_TEXT"

    if [[ -n "$EXPORT_TAR" && -f "$EXPORT_TAR" ]]; then
        rm -f "$EXPORT_TAR"
        EXPORT_TAR=""
    fi
else
    echo "[container] using cached image: ${OUT} (pass --force to rebuild)"
    if [[ "$SUBCMD" == "run" ]]; then
        update_balloon_cmd_in_image "$OUT" "$CMD_TEXT"
    elif (( ${#GUEST_CMD[@]} > 0 )); then
        update_balloon_cmd_in_image "$OUT" "$CMD_TEXT"
    fi
fi

if [[ "$SUBCMD" == "run" ]]; then
    boot_container "$OUT" "$KERNEL"
fi
