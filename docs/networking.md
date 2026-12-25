# Guest Networking (`virtio-net` + Linux TAP)

Attach a Linux TAP interface to `balloon`'s `virtio-net` MMIO device (`0xd0003000`, IRQ `8`) and give a Linux guest outbound IPv4 access via host NAT.

## Prerequisites

- Host Linux with `/dev/kvm` access (`sudo usermod -aG kvm $USER`, then re-login or `newgrp kvm`).
- `iproute2` (`ip`) and `iptables` (if your distro only ships `nftables`, install `iptables-nft` or add equivalent `nft` NAT rules).
- `balloon` built with `zig build` (`./zig-out/bin/balloon`).
- A Linux kernel + initramfs (for example, fetch the demo assets once with `./scripts/demo-linux-balloon.sh --fetch`, which populates `.balloon-demo/vmlinux` and `.balloon-demo/initramfs.cpio.gz`).

## 1. Set Up Host TAP & NAT

```bash
sudo ./scripts/setup-net.sh up
```

This is idempotent and:

- Creates `tap0` owned by `$SUDO_USER` (or `$USER`).
- Assigns `172.16.0.1/30` and brings `tap0` up.
- Enables `/proc/sys/net/ipv4/ip_forward`.
- Adds `MASQUERADE` and `FORWARD` `iptables` rules tagged with comment `balloon-tap` (auto-detecting the uplink via `ip route get 1.1.1.1`).

Override defaults with flags (or env vars `TAP`, `HOST_IP`, `GUEST_IP`, `CIDR`, `TAP_USER`, `UPLINK`):

```bash
sudo ./scripts/setup-net.sh up --tap tap0 --host-ip 172.16.0.1 --guest-ip 172.16.0.2 --cidr 30 --uplink eth0
sudo ./scripts/setup-net.sh status
```

## 2. Boot the Linux Demo with `--tap tap0`

You can use the demo script directly:

```bash
./scripts/demo-linux-balloon.sh --tap tap0
```

Or launch `balloon` manually using the exact `virtio_mmio` cmdline from `scripts/demo-linux-balloon.sh` (which registers `virtio-net` at `4K@0xd0003000:8`). Pass `--mac <xx:xx:xx:xx:xx:xx>` to override the default guest MAC (`52:54:00:ba:11:01`):

```bash
./zig-out/bin/balloon \
  --kernel .balloon-demo/vmlinux \
  --initrd .balloon-demo/initramfs.cpio.gz \
  --memory 256 \
  --api-sock /tmp/balloon.sock \
  --tap tap0 \
  --mac 52:54:00:ba:11:01 \
  --cmdline "console=ttyS0 reboot=k panic=1 pci=off virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"
```

(Exit the guest with `poweroff -f` or `Ctrl-A x`.)

## 3. Configure Networking Inside the Guest

In the guest BusyBox shell:

```sh
ip addr add 172.16.0.2/30 dev eth0
ip link set eth0 up
ip route add default via 172.16.0.1
echo "nameserver 1.1.1.1" > /etc/resolv.conf
```

## 4. Verify Connectivity & Counters

Inside the guest:

```sh
ping -c 3 172.16.0.1
ping -c 3 1.1.1.1
nslookup example.com
wget -qO- http://example.com | head -n 5
```

From a second terminal on the host, verify `net_rx_packets` and `net_tx_packets` increment (and `net_rx_dropped`/`net_tx_dropped` stay `0`) via `balloon ctl`:

```bash
./zig-out/bin/balloon ctl /tmp/balloon.sock status
```

## 5. Tear Down

When done, remove **only** the `balloon-tap` iptables rules and delete the TAP interface:

```bash
sudo ./scripts/setup-net.sh down
```

(`/proc/sys/net/ipv4/ip_forward` is intentionally left enabled so other host services are not disrupted.)

## WSL2 Notes

If you run `balloon` inside WSL2:

- WSL2's default networking mode sits behind a Hyper-V NAT virtual switch, and Windows VPNs or corporate firewalls can alter outbound routing or block forwarded packets. If `ip route get 1.1.1.1` picks an unexpected interface, pass `--uplink <ifname>` explicitly.
- Ensure `/dev/net/tun` exists and `iptables` matches the active backend (`iptables-nft` vs `iptables-legacy` — `update-alternatives --list iptables`).
- Confirm `/proc/sys/net/ipv4/ip_forward` stays `1` and check `sudo ./scripts/setup-net.sh status` if host-to-guest pings succeed (`172.16.0.1`) but internet pings (`1.1.1.1`) time out.
- In WSL2 `mirrored` networking mode, host firewall rules (Hyper-V/Windows Defender) may need to allow forwarded traffic from your guest subnet.
