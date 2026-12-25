# Container Mode (`scripts/balloon-container.sh`)

Run any OCI container image (Docker/Podman) or local rootfs tarball inside an
isolated `balloon` microVM — mini Kata Containers / Firecracker style, with zero
host root required to build the rootfs image.

## Quick start

```bash
# Interactive shell inside an isolated Alpine microVM (seccomp-bpf --jail ON)
./scripts/balloon-container.sh run alpine:latest

# One-shot command (prints [balloon-container] exit=<code> and powers off)
./scripts/balloon-container.sh run alpine:latest -- uname -a

# Exit an interactive serial console at any time
# Press: Ctrl-A x
```

## Common recipes

```bash
# Pre-build and cache .balloon-demo/containers/python_3.12-alpine.ext4
./scripts/balloon-container.sh build python:3.12-alpine

# Attach host TAP networking (after: sudo ./scripts/setup-net.sh up)
./scripts/balloon-container.sh run --tap tap0 alpine:latest -- ping -c 2 172.16.0.1

# Offline mode from a local rootfs tarball (no docker/podman needed)
./scripts/balloon-container.sh build --tar ./rootfs.tar --size-mb 16 --out /tmp/app.ext4
./scripts/balloon-container.sh run --tar ./rootfs.tar --size-mb 16 -- uname -a

# Save a sparse BLNSNAP2 snapshot on exit (with custom RAM/vCPUs/balloon/API socket)
./scripts/balloon-container.sh run alpine:latest \
  --memory 512 --cpus 4 --balloon 64 \
  --api-sock /tmp/balloon.sock \
  --save-snapshot-v2 /tmp/alpine.blnsnap2

# Mount the rootfs disk read-only or disable the seccomp-bpf jail
./scripts/balloon-container.sh run --disk-ro alpine:latest -- cat /etc/os-release
./scripts/balloon-container.sh run --no-jail alpine:latest
```

## How it works

1. Exports a flat rootfs tarball via `docker` or `podman` (`create` → `export` → `rm`), or reads `--tar <rootfs.tar>` offline.
2. Extracts the rootfs and injects:
   - `/sbin/balloon-init` (POSIX PID 1): mounts `/proc`, `/sys`, `/dev` (`devtmpfs` with `mknod` fallback for `/dev/null` and `/dev/ttyS0`), `/dev/pts`, `/dev/shm`, `/tmp`; sets hostname `balloon`, `PATH`, `HOME`, `TERM`, and `/etc/resolv.conf`; configures `eth0` as `172.16.0.2/30` via `172.16.0.1` when `--tap` attached a NIC.
   - `/etc/balloon-cmd`: baked command from `-- <cmd...>` (if non-empty, runs it in `/bin/sh`, prints `[balloon-container] exit=<code>`, calls `sync`, and powers off via `reboot -f` / `reboot=k`; if empty, spawns an interactive shell via `cttyhack /bin/sh`).
3. Packs the staged tree into an ext4 disk image without root using `fakeroot` + `mke2fs -d` (checking `PATH`, `/sbin/mke2fs`, and `/usr/sbin/mke2fs`). Cached under `.balloon-demo/containers/<slug>.ext4` (use `--force` to rebuild; on `run`, `/etc/balloon-cmd` is refreshed in-place via `debugfs -w`).
4. Boots `balloon` with `--jail` enabled by default and kernel cmdline:

   ```text
   console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda rw|ro rootwait init=/sbin/balloon-init \
     virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 \
     virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8
   ```

| MMIO Address | IRQ | Device |
| --- | --- | --- |
| `0xd0000000` | 5 | `virtio-balloon` |
| `0xd0001000` | 6 | `virtio-blk` |
| `0xd0002000` | 7 | `virtio-rng` |
| `0xd0003000` | 8 | `virtio-net` |

## Flags

| Flag | Default | Description |
| --- | --- | --- |
| `--tar <rootfs.tar>` | — | Use a local rootfs tarball (skips `docker`/`podman`) |
| `--out <path>` | `.balloon-demo/containers/<slug>.ext4` | Output ext4 image path |
| `--dir <path>` | `.balloon-demo` | Working directory for cached images and default `vmlinux` |
| `--size-mb <MiB>` | `512` | ext4 image size in MiB |
| `--memory <MiB>` | `256` | Guest RAM in MiB |
| `--cpus <N>` | `2` | Guest vCPU count (`1..16`) |
| `--tap <ifname>` | — | Attach TAP interface as `virtio-net` |
| `--balloon <MiB>` | — | Initial `virtio-balloon` inflate target in MiB |
| `--disk-ro` | off | Attach disk read-only (`ro`) |
| `--no-jail` | jail ON | Disable seccomp-bpf syscall allowlist |
| `--force` | off | Rebuild cached ext4 image |
| `--kernel <path>` | `<dir>/vmlinux` | Uncompressed ELF64 `vmlinux` |
| `--balloon-bin <path>` | `zig-out/bin/balloon` | Path to `balloon` executable |
| `--api-sock <path>` | — | UNIX control socket for `balloon ctl` |
| `--save-snapshot-v2 <p>` | — | Save sparse `BLNSNAP2` snapshot on exit |
| `-h`, `--help` | — | Show usage |
