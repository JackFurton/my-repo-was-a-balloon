# balloon

A Firecracker-style microVM runner on `/dev/kvm`, written in **pure Zig** with **zero libc**.

```
balloon ──raw syscalls──▶ /dev/kvm ──VMX/VT-x──▶ guest RAM (64-bit long mode) ──COM1──▶ stdout/stdin
```

## Build & Test

```bash
zig build test
zig build          # builds zig-out/bin/balloon (static, zero libc)
zig build guest    # builds zig-out/bin/guest-hello.elf (freestanding Zig ring-0 guest)
```

## Run

Make sure your user can access `/dev/kvm`:

```bash
sudo usermod -aG kvm $USER   # then re-login or run `newgrp kvm`
```

Then boot something:

```bash
./zig-out/bin/balloon --check                              # probe KVM API version & caps
./zig-out/bin/balloon                                      # built-in 64-bit long-mode guest
./zig-out/bin/balloon --mode real16                        # built-in 16-bit real-mode guest
./zig-out/bin/balloon --elf zig-out/bin/guest-hello.elf    # freestanding Zig ELF64 guest
./zig-out/bin/balloon --limine /path/to/duke-kernel.elf --memory 256  # Limine v6 higher-half kernel (Duke!)
./zig-out/bin/balloon --kernel /path/to/vmlinux --initrd /path/to/initrd.cpio.gz --memory 256 --cpus 2 --jail
```

## VirtIO MMIO v2 Devices

| Address | IRQ | Device | Backing |
|---|---|---|---|
| `0xD000_0000` | 5 | `virtio-balloon` (`id=5`) | `madvise(MADV_DONTNEED)` reclaim |
| `0xD000_1000` | 6 | `virtio-blk` (`id=2`) | raw disk image (`--disk`, optional `--disk-ro`) |
| `0xD000_2000` | 7 | `virtio-rng` (`id=4`) | Linux `getrandom(2)` |
| `0xD000_3000` | 8 | `virtio-net` (`id=1`) | Linux TAP interface (`--tap`) |

Example Linux cmdline suffix to register all four devices:

```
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
./zig-out/bin/balloon ctl /tmp/balloon.sock quit
```

See [docs/linux-demo.md](docs/linux-demo.md) for a full walkthrough of booting Linux + BusyBox with live balloon inflation/deflation (`./scripts/demo-linux-balloon.sh`) and testing Duke.

## Snapshots

```bash
./zig-out/bin/balloon --elf zig-out/bin/guest-hello.elf --save-snapshot vm.snap
./zig-out/bin/balloon --load-snapshot vm.snap
```

## Roadmap

- [x] **M0**: Zero-libc `/dev/kvm` wrapper, packed x86_64 paging/GDT setup, COM1 UART, 64-bit long-mode & 16-bit real-mode guest execution
- [x] **M1**: ELF64 loader, Linux `boot_params`/E820/cmdline/initrd setup, CPUID + irqchip/PIT2, COM1 RX FIFO + IRQ4, freestanding Zig test guest
- [x] **M2**: `virtio-mmio` v2 transport, split virtqueue, **`virtio-balloon`**, **`virtio-blk`**, **`virtio-rng`**, and **`virtio-net`** (TAP)
- [x] **M3**: Non-blocking UNIX domain control socket (`status` / `inflate` / `deflate` / `set` / `snapshot` / `quit`) + snapshot save/restore (`BLNSNAP1`)
- [x] **M4**: Multi-vCPU SMP (`--cpus N`), `seccomp-bpf` allowlist jailer (`--jail`), **Limine v6 protocol loader** (`--limine`) with ACPI v2 (`RSDP`/`XSDT`/`MADT`/`HPET`) tables, HPET MMIO (`0xFED0_0000`), raw-mode interactive serial console, and `balloon ctl` CLI — ready for **Duke**!
