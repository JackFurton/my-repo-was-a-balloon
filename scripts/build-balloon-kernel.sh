#!/usr/bin/env bash
# Build or inspect an x86_64 Linux vmlinux with CONFIG_VIRTIO_BALLOON=y and
# CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y for live virtio-balloon verification in `balloon`.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

KERNEL_VERSION="6.6.68"
JOBS="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
OUT="${REPO_ROOT}/.balloon-demo/vmlinux-balloon"
WORK_DIR="${REPO_ROOT}/.balloon-demo/kernel-build"
CHECK_KERNEL=""
PRINT_CONFIG=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Build a minimal uncompressed x86_64 Linux ELF64 \`vmlinux\` with virtio-balloon
and VirtIO MMIO cmdline support compiled in, or inspect an existing \`vmlinux\`.

Options:
  --check-kernel <path>     Inspect an existing vmlinux ELF for virtio-balloon
                            and virtio-mmio support (using nm, readelf, strings)
  --print-config            Print the minimal x86_64 .config fragment and exit
  --kernel-version <ver>    Linux kernel version to download/build (default: ${KERNEL_VERSION})
  --jobs <N>                Parallel make jobs (default: ${JOBS})
  --out <path>              Output vmlinux path (default: .balloon-demo/vmlinux-balloon)
  --work-dir <path>         Build/download cache directory (default: .balloon-demo/kernel-build)
  -h, --help                Show this message

Environment overrides:
  KERNEL_MIRROR             Base URL for kernel tarballs (default: https://cdn.kernel.org/pub/linux/kernel)
  CROSS_COMPILE             Optional cross-compiler prefix for non-x86_64 hosts

Examples:
  # Check an existing kernel image:
  $(basename "$0") --check-kernel .balloon-demo/vmlinux

  # Dump the kernel config fragment without downloading or building:
  $(basename "$0") --print-config

  # Build Linux ${KERNEL_VERSION} vmlinux with virtio-balloon enabled:
  $(basename "$0") --kernel-version ${KERNEL_VERSION} --jobs ${JOBS} --out .balloon-demo/vmlinux-balloon
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

emit_config_fragment() {
    cat <<'EOF'
# Minimal x86_64 kernel config fragment for `balloon` microVM + live virtio-balloon.
CONFIG_64BIT=y
CONFIG_SMP=y
CONFIG_KVM_GUEST=y
CONFIG_PCI=y

# VirtIO core, MMIO v2 cmdline transport, and balloon device (0xd0000000:5)
CONFIG_VIRTIO=y
CONFIG_VIRTIO_MENU=y
CONFIG_VIRTIO_MMIO=y
CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y
CONFIG_MEMORY_BALLOON=y
CONFIG_BALLOON_COMPACTION=y
CONFIG_VIRTIO_BALLOON=y

# Companion VirtIO devices exposed by `balloon`
# virtio-blk (0xd0001000:6), virtio-rng (0xd0002000:7), virtio-net (0xd0003000:8)
CONFIG_VIRTIO_BLK=y
CONFIG_HW_RANDOM=y
CONFIG_HW_RANDOM_VIRTIO=y
CONFIG_NET=y
CONFIG_INET=y
CONFIG_NETDEVICES=y
CONFIG_VIRTIO_NET=y

# Serial console (ttyS0)
CONFIG_TTY=y
CONFIG_SERIAL_8250=y
CONFIG_SERIAL_8250_CONSOLE=y
CONFIG_PRINTK=y

# Filesystems and initramfs
CONFIG_BLK_DEV_INITRD=y
CONFIG_RD_GZIP=y
CONFIG_DEVTMPFS=y
CONFIG_DEVTMPFS_MOUNT=y
CONFIG_EXT4_FS=y
CONFIG_PROC_FS=y
CONFIG_SYSFS=y
CONFIG_TMPFS=y
CONFIG_BINFMT_ELF=y
CONFIG_BINFMT_SCRIPT=y
EOF
}

check_kernel() {
    local path="$1"
    [[ -f "$path" ]] || die "kernel image not found: ${path}"
    [[ -s "$path" ]] || die "kernel image is empty: ${path}"

    local have_nm=0 have_readelf=0 have_strings=0
    command -v nm >/dev/null 2>&1 && have_nm=1
    command -v readelf >/dev/null 2>&1 && have_readelf=1
    command -v strings >/dev/null 2>&1 && have_strings=1

    if (( ! have_nm && ! have_readelf && ! have_strings )); then
        die "need at least one of nm, readelf, or strings to inspect ${path}"
    fi

    echo "Checking kernel: ${path}"

    local is_elf64_le=0
    if (( have_readelf )); then
        local hdr
        hdr="$(readelf -h "$path" 2>/dev/null || true)"
        if [[ -z "$hdr" ]]; then
            echo "  ELF header:        INVALID (not a readable ELF file)"
            return 1
        fi
        local elf_class elf_data elf_machine
        elf_class="$(printf '%s\n' "$hdr" | awk -F: '/Class:/ {gsub(/^ +/, "", $2); print $2}')"
        elf_data="$(printf '%s\n' "$hdr" | awk -F: '/Data:/ {gsub(/^ +/, "", $2); print $2}')"
        elf_machine="$(printf '%s\n' "$hdr" | awk -F: '/Machine:/ {gsub(/^ +/, "", $2); print $2}')"
        echo "  ELF header:        ${elf_class}, ${elf_data}, ${elf_machine}"
        if [[ "$elf_class" == "ELF64" && "$elf_data" == *"little endian"* ]]; then
            is_elf64_le=1
        fi
    elif command -v od >/dev/null 2>&1; then
        local magic
        magic="$(od -An -tx1 -N6 "$path" | tr -d ' \n')"
        if [[ "$magic" == "7f454c460201" ]]; then
            echo "  ELF header:        ELF64 little endian (magic 0x${magic})"
            is_elf64_le=1
        else
            echo "  ELF header:        NOT uncompressed ELF64 LE (magic 0x${magic})"
            return 1
        fi
    fi

    if (( ! is_elf64_le )); then
        echo "  RESULT: UNSUPPORTED (expected uncompressed little-endian ELF64 vmlinux)"
        return 1
    fi

    local balloon_sym_re='(virtio_balloon_driver_init|virtio_balloon_driver|virtballoon_changed|virtballoon_probe|fill_balloon|leak_balloon)'
    local mmio_sym_re='(virtio_mmio_init|virtio_mmio_driver|virtio_mmio_probe|vm_cmdline_set)'
    local balloon_str_re='(virtio_balloon_driver_init|virtio_balloon_driver|drivers/virtio/virtio_balloon\.c|fill_balloon|leak_balloon|virtio_balloon)'
    local mmio_cmdline_re='virtio_mmio\.device'

    local nm_balloon="" readelf_balloon="" str_balloon=""
    local nm_mmio="" readelf_mmio="" str_mmio_cmdline=""
    local has_symtab=0

    if (( have_nm )); then
        local nm_out
        nm_out="$(nm "$path" 2>/dev/null || true)"
        if [[ -n "$nm_out" ]]; then
            has_symtab=1
            nm_balloon="$(printf '%s\n' "$nm_out" | grep -E "$balloon_sym_re" | head -n 8 || true)"
            nm_mmio="$(printf '%s\n' "$nm_out" | grep -E "$mmio_sym_re" | head -n 5 || true)"
        fi
    fi

    if (( have_readelf )); then
        local re_out
        re_out="$(readelf -sW "$path" 2>/dev/null || true)"
        if printf '%s\n' "$re_out" | grep -q 'Symbol table'; then
            has_symtab=1
            readelf_balloon="$(printf '%s\n' "$re_out" | grep -E "$balloon_sym_re" | head -n 8 || true)"
            readelf_mmio="$(printf '%s\n' "$re_out" | grep -E "$mmio_sym_re" | head -n 5 || true)"
        fi
    fi

    if (( have_strings )); then
        local str_out
        str_out="$(strings "$path" 2>/dev/null || true)"
        str_balloon="$(printf '%s\n' "$str_out" | grep -E "$balloon_str_re" | sort -u | head -n 8 || true)"
        str_mmio_cmdline="$(printf '%s\n' "$str_out" | grep -E "$mmio_cmdline_re" | sort -u | head -n 4 || true)"
    fi

    local balloon_ok=0 mmio_ok=0 mmio_cmdline_ok=0
    if [[ -n "$nm_balloon" || -n "$readelf_balloon" || -n "$str_balloon" ]]; then
        balloon_ok=1
    fi
    if [[ -n "$nm_mmio" || -n "$readelf_mmio" ]]; then
        mmio_ok=1
    fi
    if [[ -n "$str_mmio_cmdline" ]]; then
        mmio_cmdline_ok=1
    fi

    if (( has_symtab )); then
        echo "  Symbol table:      present"
    else
        echo "  Symbol table:      stripped (fell back to strings)"
    fi

    if [[ -n "$nm_balloon" ]]; then
        echo "  nm virtio_balloon:"
        printf '%s\n' "$nm_balloon" | sed 's/^/    /'
    elif [[ -n "$readelf_balloon" ]]; then
        echo "  readelf virtio_balloon:"
        printf '%s\n' "$readelf_balloon" | sed 's/^/    /'
    fi

    if [[ -n "$str_balloon" ]]; then
        echo "  strings virtio_balloon:"
        printf '%s\n' "$str_balloon" | sed 's/^/    /'
    fi

    if (( mmio_ok )); then
        echo "  virtio-mmio:       FOUND"
    else
        echo "  virtio-mmio:       not detected in symbols"
    fi

    if (( mmio_cmdline_ok )); then
        echo "  virtio_mmio.device: FOUND (cmdline MMIO devices supported)"
    else
        echo "  virtio_mmio.device: not detected in strings (may need CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y)"
    fi

    if (( balloon_ok )); then
        echo "  RESULT: SUPPORTED (virtio-balloon driver present in ${path})"
        return 0
    fi

    echo "  RESULT: UNSUPPORTED (no virtio-balloon symbols or strings found in ${path})"
    return 1
}

build_kernel() {
    require_cmd curl
    require_cmd tar
    require_cmd xz
    require_cmd make
    require_cmd gcc
    require_cmd bc
    require_cmd flex
    require_cmd bison

    local major="${KERNEL_VERSION%%.*}"
    local mirror="${KERNEL_MIRROR:-https://cdn.kernel.org/pub/linux/kernel}"
    local tarball="${WORK_DIR}/linux-${KERNEL_VERSION}.tar.xz"
    local src_dir="${WORK_DIR}/linux-${KERNEL_VERSION}"
    local url="${mirror}/v${major}.x/linux-${KERNEL_VERSION}.tar.xz"
    local frag="${WORK_DIR}/balloon.config"

    mkdir -p "$WORK_DIR" "$(dirname "$OUT")"

    if [[ ! -s "$tarball" ]]; then
        echo "[build] downloading ${url}"
        curl -fL --progress-bar -o "${tarball}.tmp" "$url"
        mv "${tarball}.tmp" "$tarball"
    else
        echo "[build] using cached tarball: ${tarball}"
    fi

    if [[ ! -d "$src_dir" ]]; then
        echo "[build] extracting ${tarball}"
        tar -xf "$tarball" -C "$WORK_DIR"
    else
        echo "[build] using existing source tree: ${src_dir}"
    fi

    emit_config_fragment > "$frag"

    local make_args=("ARCH=x86_64")
    if [[ -n "${CROSS_COMPILE:-}" ]]; then
        make_args+=("CROSS_COMPILE=${CROSS_COMPILE}")
    elif [[ "$(uname -m)" != "x86_64" ]]; then
        die "non-x86_64 host ($(uname -m)); set CROSS_COMPILE=x86_64-linux-gnu- to cross-build"
    fi

    echo "[build] configuring Linux ${KERNEL_VERSION} (x86_64 defconfig + balloon fragment)"
    make -C "$src_dir" "${make_args[@]}" x86_64_defconfig

    if [[ -x "${src_dir}/scripts/kconfig/merge_config.sh" ]]; then
        (
            cd "$src_dir"
            ARCH=x86_64 CROSS_COMPILE="${CROSS_COMPILE:-}" \
                ./scripts/kconfig/merge_config.sh -m -r .config "$frag"
        )
    else
        cat "$frag" >> "${src_dir}/.config"
    fi

    make -C "$src_dir" "${make_args[@]}" olddefconfig

    echo "[build] compiling vmlinux with -j${JOBS}"
    make -C "$src_dir" "${make_args[@]}" -j"${JOBS}" vmlinux

    cp "${src_dir}/vmlinux" "${OUT}.tmp"
    mv "${OUT}.tmp" "$OUT"
    echo "[build] wrote ${OUT}"

    check_kernel "$OUT"
}

while (( $# > 0 )); do
    case "$1" in
        --check-kernel)
            [[ $# -ge 2 ]] || die "--check-kernel requires a value"
            CHECK_KERNEL="$2"
            shift 2
            ;;
        --print-config)
            PRINT_CONFIG=1
            shift
            ;;
        --kernel-version)
            [[ $# -ge 2 ]] || die "--kernel-version requires a value"
            KERNEL_VERSION="$2"
            shift 2
            ;;
        --jobs)
            [[ $# -ge 2 ]] || die "--jobs requires a value"
            JOBS="$2"
            shift 2
            ;;
        --out)
            [[ $# -ge 2 ]] || die "--out requires a value"
            OUT="$2"
            shift 2
            ;;
        --work-dir)
            [[ $# -ge 2 ]] || die "--work-dir requires a value"
            WORK_DIR="$2"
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

if (( PRINT_CONFIG )); then
    emit_config_fragment
    exit 0
fi

if [[ -n "$CHECK_KERNEL" ]]; then
    check_kernel "$CHECK_KERNEL"
    exit $?
fi

[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer (got: ${JOBS})"
build_kernel
