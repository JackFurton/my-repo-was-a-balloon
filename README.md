# balloon

A Firecracker-style microVM runner on `/dev/kvm`, written in **pure Zig** with **zero libc**.

```
balloon ──raw syscalls──▶ /dev/kvm ──VMX/VT-x──▶ guest RAM (64-bit long mode) ──COM1──▶ stdout
```

## Build & Test

```bash
zig build test
zig build
```

## Run (M0)

Make sure your user can access `/dev/kvm`:

```bash
sudo usermod -aG kvm $USER   # then re-login or run `newgrp kvm`
```

Then boot the guest:

```bash
./zig-out/bin/balloon                 # 64-bit long-mode guest (default)
./zig-out/bin/balloon --mode real16   # 16-bit real-mode guest
./zig-out/bin/balloon --check         # probe KVM API version & capabilities
```

## Roadmap

- [x] **M0**: Zero-libc `/dev/kvm` wrapper, packed x86_64 paging/GDT setup, COM1 UART, 64-bit long-mode & 16-bit real-mode guest execution
- [ ] **M1**: ELF64 / Linux `vmlinux` loader, `boot_params`/E820, irqchip/PIT2, interactive serial shell
- [ ] **M2**: `virtio-mmio` (`virtio-blk`, `virtio-console`, `virtio-rng`, `virtio-net` over TAP)
- [ ] **M3**: Live `virtio-balloon` memory inflate/deflate via control socket + multi-vCPU SMP
- [ ] **M4**: Snapshot/restore, `seccomp-bpf` jailer, boot **Duke** inside `balloon`
