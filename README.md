# balloon

A Firecracker-style microVM runner on `/dev/kvm`, written in **pure Zig** with **zero libc**.

```
balloon ──raw syscalls──▶ /dev/kvm ──VMX/VT-x──▶ guest RAM (x86_64 SMP) ──COM1──▶ stdout/stdin
```

## Verified Highlights

| Metric | Measured Result |
|---|---|
| Binary size (`ReleaseSmall`, static, zero libc) | **259 KiB** |
| Container microVM (`alpine:latest`, 2 CPUs, `--jail`) | **0.86 s** boot-to-exit |
| SMP Linux 4.14.174 (`--cpus 4`) | **`nproc == 4`** |
| Live `virtio-balloon` reclaim (`MADV_DONTNEED`) | **`+16384` pages** (`64 MiB`), **`VmRSS -1148 KiB`** |
| Bidirectional `virtio-net` + `tap0` | **`8 RX / 16 TX / 0 drops`** |
| Live `BLNSNAP2` sparse snapshot (`256 MiB` RAM) | **`26 MiB`** file, **`87 ms`** save, **`105 ms`** resume |

## Quick Start

```bash
# Build & test (Zig 0.17.1, zero libc)
zig build test --summary all
zig build                              # zig-out/bin/balloon
zig build -Doptimize=ReleaseSmall      # ~259 KiB static binary
zig build guest                        # zig-out/bin/guest-hello.elf

# Probe KVM & run the built-in 64-bit long-mode demo
./zig-out/bin/balloon --check
./zig-out/bin/balloon

# Boot from a Firecracker-style JSON config (CLI flags after --config override JSON fields)
./zig-out/bin/balloon --config examples/vm.json
./zig-out/bin/balloon --config examples/vm.json --cpus 4 --memory 512

# Persistent Alpine ext4 rootfs (virtio-blk, rootless build)
./scripts/make-alpine-rootfs.sh --fetch --boot --memory 256 --cpus 2

# Container Mode: run any OCI image or tarball inside a jailed microVM
./scripts/balloon-container.sh run alpine:latest -- uname -a

# TAP networking (virtio-net)
sudo ./scripts/setup-net.sh up
./zig-out/bin/balloon --config examples/vm.json --tap tap0

# Live BLNSNAP2 sparse snapshots (save via CLI or live control socket)
./zig-out/bin/balloon --config examples/vm.json --save-snapshot-v2 /tmp/vm.blnsnap2
./zig-out/bin/balloon --load-snapshot-v2 /tmp/vm.blnsnap2
./zig-out/bin/balloon ctl /tmp/balloon.sock snapshot-v2 /tmp/vm.blnsnap2
```

> Make sure your user can access `/dev/kvm`: `sudo usermod -aG kvm $USER` (then re-login or run `newgrp kvm`).

## JSON Config (`--config vm.json`)

[`examples/vm.json`](examples/vm.json) is a ready-to-copy Firecracker-style configuration matching `.balloon-demo/` paths and all four `virtio_mmio.device=...` registrations. Unknown fields (like `_comment` or metadata objects) are ignored, and any CLI flag passed **after** `--config` overrides the JSON value.

Supported keys (all optional): `kernel`, `initrd`, `cmdline`, `memory_mib`, `cpus`, `balloon_mib`, `disk`, `disk_ro`, `tap`, `mac`, `api_sock`, `jail`, `save_snapshot_v2`, `load_snapshot_v2`, `limine`, `elf`, `trace_resume`.

## VirtIO MMIO v2 Devices

| Address | IRQ | Device | Backing |
|---|---|---|---|
| `0xD000_0000` | 5 | `virtio-balloon` (`id=5`) | `madvise(MADV_DONTNEED)` reclaim |
| `0xD000_1000` | 6 | `virtio-blk` (`id=2`) | raw disk image (`--disk`, optional `--disk-ro`) |
| `0xD000_2000` | 7 | `virtio-rng` (`id=4`) | Linux `getrandom(2)` |
| `0xD000_3000` | 8 | `virtio-net` (`id=1`) | Linux TAP interface (`--tap`, `--mac`) |

Kernel cmdline suffix for all four devices:

```text
virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8
```

## Live Control Socket (`--api-sock`)

Use the built-in zero-libc `balloon ctl` subcommand (no `socat` needed):

```bash
./zig-out/bin/balloon ctl /tmp/balloon.sock status
./zig-out/bin/balloon ctl /tmp/balloon.sock inflate 64
./zig-out/bin/balloon ctl /tmp/balloon.sock deflate 32
./zig-out/bin/balloon ctl /tmp/balloon.sock set 16
./zig-out/bin/balloon ctl /tmp/balloon.sock snapshot vm.snap
./zig-out/bin/balloon ctl /tmp/balloon.sock snapshot-v2 vm.blnsnap2
./zig-out/bin/balloon ctl /tmp/balloon.sock quit
```

## Guides & Scripts

- **Linux + live `virtio-balloon` demo:** [docs/linux-demo.md](docs/linux-demo.md) · [`scripts/demo-linux-balloon.sh`](scripts/demo-linux-balloon.sh) · [`scripts/verify-balloon.sh`](scripts/verify-balloon.sh)
- **Persistent Alpine rootfs (`virtio-blk` ext4):** [docs/alpine-rootfs.md](docs/alpine-rootfs.md) · [`scripts/make-alpine-rootfs.sh`](scripts/make-alpine-rootfs.sh)
- **Container Mode (OCI images & rootfs tarballs):** [docs/container-mode.md](docs/container-mode.md) · [`scripts/balloon-container.sh`](scripts/balloon-container.sh)
- **Networking (`virtio-net` TAP + NAT):** [docs/networking.md](docs/networking.md) · [`scripts/setup-net.sh`](scripts/setup-net.sh)
- **Custom balloon kernel build:** [`scripts/build-balloon-kernel.sh`](scripts/build-balloon-kernel.sh)

## More Boot Modes

```bash
./zig-out/bin/balloon --mode real16                                     # 16-bit real-mode demo
./zig-out/bin/balloon --elf zig-out/bin/guest-hello.elf                 # freestanding Zig ELF64 guest
./zig-out/bin/balloon --limine /path/to/duke-kernel.elf --memory 256    # Limine v6 higher-half kernel (Duke!)
./zig-out/bin/balloon --kernel .balloon-demo/vmlinux --initrd .balloon-demo/initramfs.cpio.gz --memory 256 --cpus 4 --jail
```

## Architecture Modules

- [`src/config.zig`](src/config.zig) — Firecracker-style `--config vm.json` loader (`std.json.parseFromSlice`, unknown fields ignored)
- [`src/mptable.zig`](src/mptable.zig) — Intel MP Spec v1.4 table generator (`_MP_` + `PCMP` at `0x0009_FC00`)
- [`src/limine_mp.zig`](src/limine_mp.zig) — Limine v6 `limine_mp_response` / `limine_mp_info` builder for `--cpus > 1`
- [`src/snapshot_v2.zig`](src/snapshot_v2.zig) — Snapshots v2 (`BLNSNAP2`) sparse dirty-page format + KVM MSR/IRQCHIP/LAPIC/PIT2/UART state
- [`src/irqfd.zig`](src/irqfd.zig) — Pure-Zig `eventfd2`, `KVM_IOEVENTFD`, and `KVM_IRQFD` ABI helpers

## Roadmap

- [x] **M0**: Zero-libc `/dev/kvm` wrapper, x86_64 paging/GDT, COM1 UART, 64-bit long-mode & 16-bit real-mode demos
- [x] **M1**: ELF64 loader, Linux `boot_params`/E820/cmdline/initrd, CPUID + irqchip/PIT2, COM1 RX FIFO + IRQ4, freestanding Zig guest
- [x] **M2**: `virtio-mmio` v2 transport, split virtqueue, **`virtio-balloon`**, **`virtio-blk`**, **`virtio-rng`**, and **`virtio-net`** (TAP)
- [x] **M3**: Non-blocking UNIX control socket (`status` / `inflate` / `deflate` / `set` / `snapshot` / `snapshot-v2` / `quit`) + `BLNSNAP1` & sparse `BLNSNAP2` snapshots
- [x] **M4**: Multi-vCPU SMP (`--cpus N`), `seccomp-bpf` jailer (`--jail`), Limine v6 loader (`--limine`) with ACPI v2 + HPET, raw-mode serial console, Container Mode, and `--config vm.json`
