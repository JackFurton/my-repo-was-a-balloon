#!/usr/bin/env bash
# Compare sync MMIO vs --async-virtio (ioeventfd + irqfd) virtio-blk dd throughput
# and mmio_exits count using the balloon Alpine rootfs and demo kernel.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BALLOON_BIN="${BALLOON_BIN:-${REPO_ROOT}/zig-out/bin/balloon}"
WORKDIR="${WORKDIR:-${REPO_ROOT}/.balloon-demo}"
KERNEL="${KERNEL:-${WORKDIR}/vmlinux}"
ROOTFS="${ROOTFS:-${WORKDIR}/alpine-rootfs.ext4}"
MEMORY_MIB="${MEMORY_MIB:-256}"
CPUS="${CPUS:-1}"
SIZE_MIB="${SIZE_MIB:-32}"
BS="${BS:-1M}"
TIMEOUT_SEC="${TIMEOUT_SEC:-60}"
USE_JAIL=0
KEEP_DISK=0

DEFAULT_CMDLINE="console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda rw rootwait virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Benchmark virtio-blk dd write/read throughput and mmio_exits comparing
default sync MMIO vs --async-virtio (ioeventfd + irqfd).

Options:
  --kernel <path>        Path to uncompressed vmlinux (default: ${KERNEL})
  --disk <path>          Path to ext4 rootfs image (default: ${ROOTFS})
  --balloon-bin <path>   Path to balloon binary (default: ${BALLOON_BIN})
  --memory <MiB>         Guest RAM size in MiB (default: ${MEMORY_MIB})
  --cpus <N>             Guest vCPU count (default: ${CPUS})
  --size-mib <MiB>       dd transfer size in MiB (default: ${SIZE_MIB})
  --bs <size>            dd block size (default: ${BS})
  --timeout <sec>        Per-run timeout in seconds (default: ${TIMEOUT_SEC})
  --jail                 Pass --jail to balloon
  --keep-disk            Keep temporary copy of the rootfs image
  -h, --help             Show this message
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --kernel) KERNEL="$2"; shift 2 ;;
        --disk) ROOTFS="$2"; shift 2 ;;
        --balloon-bin) BALLOON_BIN="$2"; shift 2 ;;
        --memory) MEMORY_MIB="$2"; shift 2 ;;
        --cpus) CPUS="$2"; shift 2 ;;
        --size-mib) SIZE_MIB="$2"; shift 2 ;;
        --bs) BS="$2"; shift 2 ;;
        --timeout) TIMEOUT_SEC="$2"; shift 2 ;;
        --jail) USE_JAIL=1; shift ;;
        --keep-disk) KEEP_DISK=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

[[ -x "${BALLOON_BIN}" ]] || die "balloon binary not found or not executable: ${BALLOON_BIN} (run zig build)"
[[ -f "${KERNEL}" ]] || die "kernel not found: ${KERNEL}"
[[ -f "${ROOTFS}" ]] || die "rootfs disk not found: ${ROOTFS}"
[[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is not read/write accessible"

TMP_DIR="$(mktemp -d -t balloon-bench-virtio.XXXXXX)"
cleanup() {
    if [[ "${KEEP_DISK}" -eq 0 ]]; then
        rm -rf "${TMP_DIR}"
    else
        echo "kept temp dir: ${TMP_DIR}"
    fi
}
trap cleanup EXIT

run_case() {
    local label="$1"
    shift
    local disk_copy="${TMP_DIR}/${label}.ext4"
    local log_file="${TMP_DIR}/${label}.log"

    cp --sparse=auto "${ROOTFS}" "${disk_copy}"

    local cmdline="${DEFAULT_CMDLINE} init=/bin/sh"
    local -a extra_args=("$@")
    if [[ "${USE_JAIL}" -eq 1 ]]; then
        extra_args+=("--jail")
    fi

    echo "=== Running mode: ${label} (size=${SIZE_MIB}MiB, bs=${BS}, mem=${MEMORY_MIB}MiB, cpus=${CPUS}) ==="

    local start_ns end_ns elapsed_s
    start_ns="$(date +%s%N)"
    set +e
    (
        sleep 2
        while IFS= read -r line; do
            printf '%s\n' "${line}"
            sleep 0.3
        done <<EOF
mount -t proc proc /proc 2>/dev/null || true
echo "BENCH_WRITE_START"
dd if=/dev/zero of=/bench.bin bs=${BS} count=${SIZE_MIB} conv=fsync 2>&1
echo "BENCH_READ_START"
sync
echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
dd if=/bench.bin of=/dev/null bs=${BS} count=${SIZE_MIB} 2>&1
echo "BENCH_DONE"
rm -f /bench.bin
sync
reboot -f
EOF
    ) | timeout "${TIMEOUT_SEC}" "${BALLOON_BIN}" \
        --kernel "${KERNEL}" \
        --disk "${disk_copy}" \
        --memory "${MEMORY_MIB}" \
        --cpus "${CPUS}" \
        --cmdline "${cmdline}" \
        "${extra_args[@]}" \
        > "${log_file}" 2>&1
    local rc=$?
    set -e
    end_ns="$(date +%s%N)"
    elapsed_s="$(awk -v s="${start_ns}" -v e="${end_ns}" 'BEGIN { printf "%.2f", (e - s) / 1e9 }')"

    local summary_line mmio_exits io_exits
    summary_line="$(grep -aE '^\[balloon\] action=' "${log_file}" | tr -d '\r' | tail -n 1 || true)"
    mmio_exits="$(echo "${summary_line}" | sed -n 's/.*mmio_exits=\([0-9]*\).*/\1/p')"
    io_exits="$(echo "${summary_line}" | sed -n 's/.*io_exits=\([0-9]*\).*/\1/p')"

    echo "  exit_code:   ${rc} (wall: ${elapsed_s}s)"
    echo "  io_exits:    ${io_exits:-n/a}"
    echo "  mmio_exits:  ${mmio_exits:-n/a}"
    grep -aE 'copied|bytes|async virtio|\[balloon\] action=' "${log_file}" | tr -d '\r' | sed 's/^/  | /' || true
    echo
}

run_case "sync"
run_case "async-virtio" "--async-virtio"
