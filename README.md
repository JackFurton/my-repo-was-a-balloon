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
./zig-out/bin/balloon --kernel /path/to/vmlinux --initrd /path/to/initrd.cpio.gz --memory 256
```

## Roadmap

- [x] **M0**: Zero-libc `/dev/kvm` wrapper, packed x86_64 paging/GDT setup, COM1 UART, 64-bit long-mode & 16-bit real-mode guest execution
- [x] **M1**: ELF64 loader, Linux `boot_params`/E820/cmdline/initrd setup, CPUID + irqchip/PIT2, COM1 RX FIFO + IRQ4, freestanding Zig test guest
- [x] **M2 (partial)**: `virtio-mmio` v2 transport, split virtqueue, and namesake **`virtio-balloon`** (`madvise(MADV_DONTNEED)` reclaim)
- [ ] **M2 (next)**: `virtio-blk`, `virtio-console`, `virtio-rng`, `virtio-net` over TAP
- [ ] **M3**: Control socket for live balloon inflate/deflate + multi-vCPU SMP
- [ ] **M4**: Snapshot/restore, `seccomp-bpf` jailer, boot **Duke** inside `balloon`
