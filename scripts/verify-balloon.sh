#!/usr/bin/env bash
# Automated live virtio-balloon verification harness for `balloon`.
# Boots a Linux vmlinux + initramfs with virtio_mmio.device=4K@0xd0000000:5,
# verifies balloon inflate (inflated_pages/reclaim_calls + host VmRSS delta)
# and deflate (deflated_pages) via `balloon ctl`, and shuts down cleanly.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Defaults match src/main.zig and scripts/demo-linux-balloon.sh verbatim.
DEFAULT_CMDLINE="console=ttyS0 reboot=k panic=1 pci=off virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"

BALLOON_BIN="${BALLOON_BIN:-${REPO_ROOT}/zig-out/bin/balloon}"
KERNEL=""
INITRD="${REPO_ROOT}/.balloon-demo/initramfs.cpio.gz"
MEMORY_MIB=256
INFLATE_MB=64
DEFLATE_MB=""
API_SOCK="/tmp/balloon-verify.sock"
TIMEOUT_SEC=30
CMDLINE="${DEFAULT_CMDLINE}"
LOG_FILE=""
TEMP_LOG=0

VM_PID=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Run an automated live virtio-balloon inflate/deflate test against \`balloon\`.

Options:
  --kernel <path>        Uncompressed x86_64 ELF64 vmlinux
                         (default: .balloon-demo/vmlinux-balloon if present,
                         else .balloon-demo/vmlinux)
  --initrd <path>        Initramfs cpio.gz image (default: .balloon-demo/initramfs.cpio.gz)
  --balloon-bin <path>   Path to balloon binary (default: zig-out/bin/balloon)
  --memory <MiB>         Guest RAM size in MiB (default: ${MEMORY_MIB})
  --inflate-mb <MiB>     Balloon inflate target delta in MiB (default: ${INFLATE_MB})
  --deflate-mb <MiB>     Balloon deflate delta in MiB (default: same as --inflate-mb)
  --api-sock <path>      UNIX control socket path (default: ${API_SOCK})
  --timeout <sec>        Poll timeout in seconds for socket/inflate/deflate (default: ${TIMEOUT_SEC})
  --cmdline <string>     Override kernel command line
  --log <path>           Redirect guest/VMM output to this log file (default: temp file)
  -h, --help             Show this message

Environment overrides:
  BALLOON_BIN            Same as --balloon-bin

Flow:
  1. Launch \`balloon\` with stdout/stderr redirected to log and --api-sock.
  2. Wait for control socket readiness and print baseline \`status\` JSON + host VmRSS.
  3. Send \`balloon ctl <sock> inflate <inflate-mb>\` and poll \`status\` until
     \`inflated_pages\` or \`reclaim_calls\` increases (with timeout).
  4. Print post-inflate \`status\` JSON and guest/host RSS delta.
  5. Send \`balloon ctl <sock> deflate <deflate-mb>\` and poll \`status\` until
     \`deflated_pages\` increases (with timeout).
  6. Send \`balloon ctl <sock> quit\` and verify clean exit.
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

read_vm_rss_kb() {
    local pid="$1"
    awk '/^VmRSS:/ {print $2; found=1} END {if (!found) print 0}' "/proc/${pid}/status" 2>/dev/null || echo 0
}

json_int() {
    local json="$1"
    local field="$2"
    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$json" | python3 -c '
import json, sys
data = json.load(sys.stdin)
print(int(data[sys.argv[1]]))
' "$field"
    else
        printf '%s' "$json" | sed -nE "s/.*\"${field}\"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p" | head -n 1
    fi
}

ctl() {
    "$BALLOON_BIN" ctl "$API_SOCK" "$@"
}

print_log_tail() {
    if [[ -n "$LOG_FILE" && -f "$LOG_FILE" ]]; then
        echo "--- last 40 lines of ${LOG_FILE} ---" >&2
        tail -n 40 "$LOG_FILE" >&2 || true
        echo "--- end log ---" >&2
    fi
}

cleanup() {
    local exit_code=$?
    trap - EXIT INT TERM

    if [[ -n "$VM_PID" ]] && kill -0 "$VM_PID" 2>/dev/null; then
        if [[ -S "$API_SOCK" ]]; then
            "$BALLOON_BIN" ctl "$API_SOCK" quit >/dev/null 2>&1 || true
        fi
        local waited=0
        while kill -0 "$VM_PID" 2>/dev/null && (( waited < 20 )); do
            sleep 0.1
            waited=$((waited + 1))
        done
        if kill -0 "$VM_PID" 2>/dev/null; then
            kill "$VM_PID" 2>/dev/null || true
            wait "$VM_PID" 2>/dev/null || true
        fi
    fi

    if [[ -S "$API_SOCK" ]]; then
        rm -f "$API_SOCK"
    fi

    if (( exit_code != 0 )); then
        print_log_tail
    fi

    if (( TEMP_LOG )) && [[ -n "$LOG_FILE" && -f "$LOG_FILE" ]]; then
        if (( exit_code == 0 )); then
            rm -f "$LOG_FILE"
        else
            echo "[verify] kept failure log: ${LOG_FILE}" >&2
        fi
    fi

    exit "$exit_code"
}

while (( $# > 0 )); do
    case "$1" in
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
        --inflate-mb)
            [[ $# -ge 2 ]] || die "--inflate-mb requires a value"
            INFLATE_MB="$2"
            shift 2
            ;;
        --deflate-mb)
            [[ $# -ge 2 ]] || die "--deflate-mb requires a value"
            DEFLATE_MB="$2"
            shift 2
            ;;
        --api-sock)
            [[ $# -ge 2 ]] || die "--api-sock requires a value"
            API_SOCK="$2"
            shift 2
            ;;
        --timeout)
            [[ $# -ge 2 ]] || die "--timeout requires a value"
            TIMEOUT_SEC="$2"
            shift 2
            ;;
        --cmdline)
            [[ $# -ge 2 ]] || die "--cmdline requires a value"
            CMDLINE="$2"
            shift 2
            ;;
        --log)
            [[ $# -ge 2 ]] || die "--log requires a value"
            LOG_FILE="$2"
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

DEFLATE_MB="${DEFLATE_MB:-$INFLATE_MB}"

if [[ -z "$KERNEL" ]]; then
    if [[ -f "${REPO_ROOT}/.balloon-demo/vmlinux-balloon" ]]; then
        KERNEL="${REPO_ROOT}/.balloon-demo/vmlinux-balloon"
    else
        KERNEL="${REPO_ROOT}/.balloon-demo/vmlinux"
    fi
fi

[[ "$MEMORY_MIB" =~ ^[1-9][0-9]*$ ]] || die "--memory must be a positive integer (got: ${MEMORY_MIB})"
[[ "$INFLATE_MB" =~ ^[1-9][0-9]*$ ]] || die "--inflate-mb must be a positive integer (got: ${INFLATE_MB})"
[[ "$DEFLATE_MB" =~ ^[1-9][0-9]*$ ]] || die "--deflate-mb must be a positive integer (got: ${DEFLATE_MB})"
[[ "$TIMEOUT_SEC" =~ ^[1-9][0-9]*$ ]] || die "--timeout must be a positive integer (got: ${TIMEOUT_SEC})"
(( INFLATE_MB < MEMORY_MIB )) || die "--inflate-mb (${INFLATE_MB}) must be less than --memory (${MEMORY_MIB})"

[[ -x "$BALLOON_BIN" ]] || die "balloon binary not found or not executable: ${BALLOON_BIN} (run \`zig build\` first)"
[[ -f "$KERNEL" ]] || die "kernel not found: ${KERNEL} (pass --kernel or build with scripts/build-balloon-kernel.sh)"
[[ -f "$INITRD" ]] || die "initrd not found: ${INITRD} (pass --initrd or fetch with scripts/demo-linux-balloon.sh --fetch)"
[[ -e /dev/kvm ]] || die "/dev/kvm not found. Is KVM / nested virtualization enabled?"
[[ -r /dev/kvm && -w /dev/kvm ]] || die "permission denied on /dev/kvm"

if [[ -z "$LOG_FILE" ]]; then
    LOG_FILE="$(mktemp /tmp/balloon-verify.XXXXXX.log)"
    TEMP_LOG=1
fi

rm -f "$API_SOCK"
trap cleanup EXIT INT TERM

echo "[verify] kernel:     ${KERNEL}"
echo "[verify] initrd:     ${INITRD}"
echo "[verify] memory:     ${MEMORY_MIB} MiB"
echo "[verify] inflate:    ${INFLATE_MB} MiB (deflate: ${DEFLATE_MB} MiB)"
echo "[verify] api-sock:   ${API_SOCK}"
echo "[verify] log:        ${LOG_FILE}"

"$BALLOON_BIN" \
    --kernel "$KERNEL" \
    --initrd "$INITRD" \
    --memory "$MEMORY_MIB" \
    --api-sock "$API_SOCK" \
    --cmdline "$CMDLINE" \
    </dev/null >"$LOG_FILE" 2>&1 &
VM_PID=$!

# 1. Wait for control socket readiness.
max_polls=$((TIMEOUT_SEC * 5))
ready=0
for (( i = 0; i < max_polls; i++ )); do
    if ! kill -0 "$VM_PID" 2>/dev/null; then
        wait "$VM_PID" || true
        VM_PID=""
        die "balloon exited before control socket became ready"
    fi
    if [[ -S "$API_SOCK" ]] && status_before="$(ctl status 2>/dev/null)" && [[ -n "$status_before" ]]; then
        ready=1
        break
    fi
    sleep 0.2
done
(( ready )) || die "timed out waiting for control socket ${API_SOCK} (${TIMEOUT_SEC}s)"

# Brief settle so the guest kernel can boot and probe virtio-mmio devices.
sleep 2
kill -0 "$VM_PID" 2>/dev/null || die "balloon exited during guest boot"

status_before="$(ctl status)"
rss_before_kb="$(read_vm_rss_kb "$VM_PID")"
base_inflated="$(json_int "$status_before" inflated_pages)"
base_deflated="$(json_int "$status_before" deflated_pages)"
base_reclaim="$(json_int "$status_before" reclaim_calls)"
base_actual="$(json_int "$status_before" balloon_actual_pages)"

echo "[verify] BEFORE inflate:"
echo "  status: ${status_before}"
echo "  host VmRSS: ${rss_before_kb} KiB ($((rss_before_kb / 1024)) MiB)"

# 2. Inflate balloon and poll until inflated_pages / reclaim_calls increase.
echo "[verify] sending: inflate ${INFLATE_MB}"
inflate_reply="$(ctl inflate "$INFLATE_MB")"
echo "  reply:  ${inflate_reply}"

inflate_polls=$((TIMEOUT_SEC * 2))
inflate_ok=0
status_after_inflate="$status_before"
for (( i = 0; i < inflate_polls; i++ )); do
    kill -0 "$VM_PID" 2>/dev/null || die "balloon exited while waiting for inflate"
    status_after_inflate="$(ctl status)"
    cur_inflated="$(json_int "$status_after_inflate" inflated_pages)"
    cur_reclaim="$(json_int "$status_after_inflate" reclaim_calls)"
    if (( cur_inflated > base_inflated || cur_reclaim > base_reclaim )); then
        inflate_ok=1
        break
    fi
    sleep 0.5
done
(( inflate_ok )) || die "timed out after ${TIMEOUT_SEC}s waiting for inflated_pages/reclaim_calls to increase (last status: ${status_after_inflate})"

# Give the guest driver a moment to finish draining the full inflate batch.
sleep 1
status_after_inflate="$(ctl status)"
rss_after_inflate_kb="$(read_vm_rss_kb "$VM_PID")"
after_inflated="$(json_int "$status_after_inflate" inflated_pages)"
after_reclaim="$(json_int "$status_after_inflate" reclaim_calls)"
after_actual="$(json_int "$status_after_inflate" balloon_actual_pages)"

delta_inflated=$((after_inflated - base_inflated))
delta_reclaim=$((after_reclaim - base_reclaim))
delta_actual=$((after_actual - base_actual))
delta_rss_kb=$((rss_after_inflate_kb - rss_before_kb))

echo "[verify] AFTER inflate:"
echo "  status: ${status_after_inflate}"
echo "  host VmRSS: ${rss_after_inflate_kb} KiB ($((rss_after_inflate_kb / 1024)) MiB)"
echo "  deltas: inflated_pages=+${delta_inflated}, reclaim_calls=+${delta_reclaim}, balloon_actual_pages=+${delta_actual} ($(((delta_inflated * 4) / 1024)) MiB inflated), host_VmRSS=${delta_rss_kb} KiB ($((delta_rss_kb / 1024)) MiB)"

# 3. Deflate balloon and poll until deflated_pages increases.
echo "[verify] sending: deflate ${DEFLATE_MB}"
deflate_reply="$(ctl deflate "$DEFLATE_MB")"
echo "  reply:  ${deflate_reply}"

deflate_ok=0
status_after_deflate="$status_after_inflate"
for (( i = 0; i < inflate_polls; i++ )); do
    kill -0 "$VM_PID" 2>/dev/null || die "balloon exited while waiting for deflate"
    status_after_deflate="$(ctl status)"
    cur_deflated="$(json_int "$status_after_deflate" deflated_pages)"
    if (( cur_deflated > base_deflated )); then
        deflate_ok=1
        break
    fi
    sleep 0.5
done
(( deflate_ok )) || die "timed out after ${TIMEOUT_SEC}s waiting for deflated_pages to increase (last status: ${status_after_deflate})"

sleep 1
status_after_deflate="$(ctl status)"
rss_after_deflate_kb="$(read_vm_rss_kb "$VM_PID")"
after_deflated="$(json_int "$status_after_deflate" deflated_pages)"
delta_deflated=$((after_deflated - base_deflated))

echo "[verify] AFTER deflate:"
echo "  status: ${status_after_deflate}"
echo "  host VmRSS: ${rss_after_deflate_kb} KiB ($((rss_after_deflate_kb / 1024)) MiB)"
echo "  deltas: deflated_pages=+${delta_deflated} ($(((delta_deflated * 4) / 1024)) MiB deflated)"

# 4. Clean shutdown via control socket.
echo "[verify] sending: quit"
quit_reply="$(ctl quit)"
echo "  reply:  ${quit_reply}"

vm_rc=0
wait "$VM_PID" || vm_rc=$?
VM_PID=""
(( vm_rc == 0 )) || die "balloon exited with non-zero status ${vm_rc} after quit"

echo "[verify] PASS: live virtio-balloon inflate (+${delta_inflated} pages, reclaim +${delta_reclaim}) and deflate (+${delta_deflated} pages) succeeded"
