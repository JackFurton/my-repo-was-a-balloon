#!/usr/bin/env bash
# Configure (up), tear down (down), or inspect (status) a Linux TAP + NAT setup
# for `balloon --tap <ifname>`.

set -euo pipefail

TAP="${TAP:-tap0}"
HOST_IP="${HOST_IP:-172.16.0.1}"
GUEST_IP="${GUEST_IP:-172.16.0.2}"
CIDR="${CIDR:-30}"
TAP_USER="${TAP_USER:-${SUDO_USER:-${USER:-}}}"
UPLINK="${UPLINK:-}"
RULE_COMMENT="balloon-tap"
ACTION=""

DEFAULT_CMDLINE="console=ttyS0 reboot=k panic=1 pci=off virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"

usage() {
    cat <<EOF
Usage: $(basename "$0") [up|down|status] [options]

Manage an idempotent Linux TAP interface and IPv4 NAT rules for \`balloon --tap\`.
All iptables rules created by this script are tagged with comment "${RULE_COMMENT}"
so \`down\` removes only the rules it added.

Subcommands:
  up                 Create TAP, assign host IP, enable IPv4 forwarding, add NAT rules (default)
  down               Delete "${RULE_COMMENT}" iptables rules and remove the TAP interface
  status             Show TAP link/addr state, ip_forward, and tagged NAT/FORWARD rules

Options (also configurable via environment variables):
  --tap <ifname>     TAP interface name (default: ${TAP}; env: TAP)
  --host-ip <ipv4>   Host-side IPv4 address (default: ${HOST_IP}; env: HOST_IP)
  --guest-ip <ipv4>  Guest-side IPv4 address for printed instructions (default: ${GUEST_IP}; env: GUEST_IP)
  --cidr <1..31>     IPv4 prefix length (default: ${CIDR}; env: CIDR)
  --user <name>      Host user allowed to open the TAP device (default: \${SUDO_USER:-\$USER}; env: TAP_USER)
  --uplink <ifname>  Host uplink interface for NAT (default: auto via \`ip route get 1.1.1.1\`; env: UPLINK)
  -h, --help         Show this message

Examples:
  sudo $(basename "$0") up
  sudo $(basename "$0") status
  sudo $(basename "$0") down
  sudo $(basename "$0") up --tap tap1 --host-ip 172.16.1.1 --guest-ip 172.16.1.2 --uplink eth0
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

require_root() {
    if (( EUID != 0 )); then
        die "this command modifies host networking and must run as root (try: sudo $0 $*)"
    fi
}

require_ip() {
    command -v ip >/dev/null 2>&1 || die "required command not found: ip (install iproute2)"
}

require_iptables() {
    if ! command -v iptables >/dev/null 2>&1; then
        cat >&2 <<EOF
error: required command not found: iptables
hint:  install \`iptables\` (or \`iptables-nft\`), or if you use \`nftables\` directly,
       add equivalent NAT masquerade and forward rules for your subnet and TAP device.
EOF
        exit 1
    fi
}

validate_ifname() {
    local name="$1"
    local label="$2"
    [[ -n "$name" ]] || die "${label} cannot be empty"
    (( ${#name} <= 15 )) || die "${label} exceeds Linux 15-character limit: ${name}"
    [[ "$name" =~ ^[a-zA-Z0-9._-]+$ ]] || die "invalid ${label}: ${name}"
}

validate_ipv4() {
    local ip="$1"
    local label="$2"
    local IFS='.'
    local -a octets
    read -r -a octets <<< "$ip"
    [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid ${label} IPv4 address: ${ip}"
    (( ${#octets[@]} == 4 )) || die "invalid ${label} IPv4 address: ${ip}"
    local oct
    for oct in "${octets[@]}"; do
        (( 10#$oct >= 0 && 10#$oct <= 255 )) || die "invalid ${label} IPv4 address (octet out of range): ${ip}"
    done
}

validate_cidr() {
    local c="$1"
    [[ "$c" =~ ^[0-9]+$ ]] || die "invalid --cidr value: ${c}"
    (( 10#$c >= 1 && 10#$c <= 31 )) || die "--cidr must be between 1 and 31 (got ${c})"
}

ip_to_int() {
    local a b c d
    IFS='.' read -r a b c d <<< "$1"
    echo $(( ((10#$a) << 24) | ((10#$b) << 16) | ((10#$c) << 8) | (10#$d) ))
}

int_to_ip() {
    local n="$1"
    echo "$(( (n >> 24) & 255 )).$(( (n >> 16) & 255 )).$(( (n >> 8) & 255 )).$(( n & 255 ))"
}

network_cidr() {
    local ip_int cidr mask net_int
    ip_int="$(ip_to_int "$1")"
    cidr=$(( 10#$2 ))
    mask=$(( (0xFFFFFFFF << (32 - cidr)) & 0xFFFFFFFF ))
    net_int=$(( ip_int & mask ))
    echo "$(int_to_ip "$net_int")/${cidr}"
}

detect_uplink() {
    ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

ensure_rule() {
    local table="$1"
    local chain="$2"
    shift 2
    if iptables -t "$table" -C "$chain" "$@" 2>/dev/null; then
        echo "[net] iptables ${table}/${chain} rule already present"
    else
        iptables -t "$table" -A "$chain" "$@"
        echo "[net] added iptables ${table}/${chain} rule"
    fi
}

delete_tagged_rules() {
    local table="$1"
    local chain="$2"
    local nums num deleted=0

    nums="$(iptables -t "$table" -S "$chain" 2>/dev/null \
        | awk -v chain="$chain" -v cmt="$RULE_COMMENT" '
            $1 == "-A" && $2 == chain {
                idx++
                for (i = 3; i < NF; i++) {
                    if ($i == "--comment" && ($(i + 1) == cmt || $(i + 1) == "\"" cmt "\"")) {
                        print idx
                        break
                    }
                }
            }
        ' \
        | sort -rn)"

    if [[ -n "$nums" ]]; then
        while IFS= read -r num; do
            [[ -z "$num" ]] && continue
            iptables -t "$table" -D "$chain" "$num"
            deleted=$((deleted + 1))
        done <<< "$nums"
    fi
    echo "[net] removed ${deleted} tagged rule(s) from ${table}/${chain}"
}

print_tagged_rules() {
    local table="$1"
    local chain="$2"
    local matches
    matches="$(iptables -t "$table" -S "$chain" 2>/dev/null \
        | awk -v chain="$chain" -v cmt="$RULE_COMMENT" '
            $1 == "-A" && $2 == chain {
                for (i = 3; i < NF; i++) {
                    if ($i == "--comment" && ($(i + 1) == cmt || $(i + 1) == "\"" cmt "\"")) {
                        print "  " $0
                        break
                    }
                }
            }
        ' || true)"
    if [[ -n "$matches" ]]; then
        echo "$matches"
    else
        echo "  (none)"
    fi
}

cmd_up() {
    require_root "up"
    require_ip
    require_iptables

    validate_ifname "$TAP" "--tap"
    validate_ipv4 "$HOST_IP" "--host-ip"
    validate_ipv4 "$GUEST_IP" "--guest-ip"
    validate_cidr "$CIDR"
    [[ "$HOST_IP" != "$GUEST_IP" ]] || die "--host-ip and --guest-ip must differ (${HOST_IP})"

    local host_net guest_net
    host_net="$(network_cidr "$HOST_IP" "$CIDR")"
    guest_net="$(network_cidr "$GUEST_IP" "$CIDR")"
    [[ "$host_net" == "$guest_net" ]] || die "--host-ip (${HOST_IP}/${CIDR}) and --guest-ip (${GUEST_IP}/${CIDR}) are in different subnets (${host_net} vs ${guest_net})"

    [[ -n "$TAP_USER" ]] || die "could not determine TAP owner user (pass --user <name>)"
    id "$TAP_USER" >/dev/null 2>&1 || die "user does not exist: ${TAP_USER}"

    if [[ -z "$UPLINK" ]]; then
        UPLINK="$(detect_uplink || true)"
    fi
    [[ -n "$UPLINK" ]] || die "could not auto-detect uplink via \`ip route get 1.1.1.1\` (pass --uplink <ifname>)"
    validate_ifname "$UPLINK" "--uplink"
    ip link show dev "$UPLINK" >/dev/null 2>&1 || die "uplink interface not found: ${UPLINK}"

    if ip link show dev "$TAP" >/dev/null 2>&1; then
        [[ -e "/sys/class/net/${TAP}/tun_flags" ]] || die "interface ${TAP} already exists and is not a TUN/TAP device"
        echo "[net] TAP interface ${TAP} already exists"
    else
        ip tuntap add dev "$TAP" mode tap user "$TAP_USER"
        echo "[net] created TAP interface ${TAP} (owner: ${TAP_USER})"
    fi

    ip addr replace "${HOST_IP}/${CIDR}" dev "$TAP"
    ip link set dev "$TAP" up
    echo "[net] configured ${TAP} with ${HOST_IP}/${CIDR} (UP)"

    if [[ "$(cat /proc/sys/net/ipv4/ip_forward)" != "1" ]]; then
        printf '1\n' > /proc/sys/net/ipv4/ip_forward
        echo "[net] enabled /proc/sys/net/ipv4/ip_forward"
    else
        echo "[net] /proc/sys/net/ipv4/ip_forward already 1"
    fi

    ensure_rule nat POSTROUTING \
        -s "$host_net" -o "$UPLINK" \
        -m comment --comment "$RULE_COMMENT" \
        -j MASQUERADE
    ensure_rule filter FORWARD \
        -i "$TAP" -o "$UPLINK" \
        -m comment --comment "$RULE_COMMENT" \
        -j ACCEPT
    ensure_rule filter FORWARD \
        -i "$UPLINK" -o "$TAP" \
        -m conntrack --ctstate RELATED,ESTABLISHED \
        -m comment --comment "$RULE_COMMENT" \
        -j ACCEPT

    cat <<EOF

[net] Ready: tap=${TAP} host=${HOST_IP}/${CIDR} guest=${GUEST_IP}/${CIDR} subnet=${host_net} uplink=${UPLINK} user=${TAP_USER}

Launch balloon with virtio-net attached (0xd0003000, IRQ 8):
  ./zig-out/bin/balloon \\
    --kernel .balloon-demo/vmlinux \\
    --initrd .balloon-demo/initramfs.cpio.gz \\
    --memory 256 \\
    --api-sock /tmp/balloon.sock \\
    --tap ${TAP} \\
    --cmdline "${DEFAULT_CMDLINE}"

Inside the Linux guest shell, run:
  ip addr add ${GUEST_IP}/${CIDR} dev eth0
  ip link set eth0 up
  ip route add default via ${HOST_IP}
  echo "nameserver 1.1.1.1" > /etc/resolv.conf

Tear down later with:
  sudo $0 down --tap ${TAP}
EOF
}

cmd_down() {
    require_root "down"
    require_ip
    require_iptables

    validate_ifname "$TAP" "--tap"

    delete_tagged_rules nat POSTROUTING
    delete_tagged_rules filter FORWARD

    if ip link show dev "$TAP" >/dev/null 2>&1; then
        [[ -e "/sys/class/net/${TAP}/tun_flags" ]] || die "refusing to delete non-TUN/TAP interface: ${TAP}"
        ip link set dev "$TAP" down || true
        ip tuntap del dev "$TAP" mode tap
        echo "[net] removed TAP interface ${TAP}"
    else
        echo "[net] TAP interface ${TAP} already absent"
    fi

    echo "[net] note: /proc/sys/net/ipv4/ip_forward left unchanged (may be used by other host services)"
}

cmd_status() {
    require_ip
    validate_ifname "$TAP" "--tap"

    echo "TAP (${TAP}):"
    if ip link show dev "$TAP" >/dev/null 2>&1; then
        ip -4 addr show dev "$TAP" | sed 's/^/  /'
    else
        echo "  not present"
    fi

    echo "IPv4 forwarding:"
    echo "  /proc/sys/net/ipv4/ip_forward = $(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unknown)"

    echo "iptables rules (comment: ${RULE_COMMENT}):"
    if ! command -v iptables >/dev/null 2>&1; then
        echo "  iptables not found (if using nftables, inspect with \`sudo nft list ruleset\`)"
    elif (( EUID != 0 )); then
        echo "  run with sudo to inspect iptables rules (sudo $0 status --tap ${TAP})"
    else
        echo "  nat POSTROUTING:"
        print_tagged_rules nat POSTROUTING
        echo "  filter FORWARD:"
        print_tagged_rules filter FORWARD
    fi
}

while (( $# > 0 )); do
    case "$1" in
        up|down|status)
            [[ -z "$ACTION" ]] || die "multiple subcommands specified: ${ACTION} and $1"
            ACTION="$1"
            shift
            ;;
        --tap)
            [[ $# -ge 2 ]] || die "--tap requires a value"
            TAP="$2"
            shift 2
            ;;
        --host-ip)
            [[ $# -ge 2 ]] || die "--host-ip requires a value"
            HOST_IP="$2"
            shift 2
            ;;
        --guest-ip)
            [[ $# -ge 2 ]] || die "--guest-ip requires a value"
            GUEST_IP="$2"
            shift 2
            ;;
        --cidr)
            [[ $# -ge 2 ]] || die "--cidr requires a value"
            CIDR="$2"
            shift 2
            ;;
        --user)
            [[ $# -ge 2 ]] || die "--user requires a value"
            TAP_USER="$2"
            shift 2
            ;;
        --uplink)
            [[ $# -ge 2 ]] || die "--uplink requires a value"
            UPLINK="$2"
            shift 2
            ;;
        -h|--help|help)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1 (try --help)"
            ;;
    esac
done

ACTION="${ACTION:-up}"

case "$ACTION" in
    up) cmd_up ;;
    down) cmd_down ;;
    status) cmd_status ;;
esac
