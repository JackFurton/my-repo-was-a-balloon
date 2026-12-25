# Linux Demo & Duke (`--limine`) Guide

Boot an uncompressed x86_64 Linux `vmlinux` with a BusyBox shell inside `balloon`, control the `virtio-balloon` device live over `--api-sock`, and verify both guest memory (`free -m`) and host RSS drop.

## Prerequisites

- Host Linux with `/dev/kvm` access (`sudo usermod -aG kvm $USER`, then re-login or `newgrp kvm`).
- `balloon` built with `zig build` (outputs `zig-out/bin/balloon`, static, zero libc).
- `socat` on the host for sending commands to `--api-sock`.
- An **uncompressed** x86_64 ELF64 `vmlinux` (not `bzImage`/`vmlinuz`, and `<= 256 MiB` due to `MAX_IMAGE_BYTES` in `src/main.zig`).
  - For live ballooning, build/choose a kernel with `CONFIG_VIRTIO_MMIO=y`, `CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y`, and `CONFIG_VIRTIO_BALLOON=y`.
  - If you only have a compressed `bzImage`/`vmlinuz`, extract the ELF64 `vmlinux` with `scripts/extract-vmlinux` from the Linux source tree.

## 1. Boot Linux + BusyBox

Use the helper script to fetch a minimal `vmlinux` + static BusyBox `initramfs.cpio.gz` into `.balloon-demo/` and boot it:

```bash
zig build
./scripts/demo-linux-balloon.sh --fetch
```

Press `Ctrl-A x` to exit the interactive serial console cleanly and restore your terminal (`Ctrl-A h` for help, `Ctrl-A a` to send a literal `Ctrl-A`), or run `poweroff -f` from inside Linux.

The generated initramfs symlinks the full BusyBox applet set into `/bin` (excluding `init`), mounts `/proc`, `/sys`, `/dev` (`devtmpfs` with `mknod` fallback), `/dev/pts`, `/dev/shm`, and `/tmp`, populates minimal `/etc/{passwd,group,hostname,hosts,resolv.conf}`, and launches a `root@balloon:\w # ` shell with `HOME=/root`, `PATH=/bin:/sbin:/usr/bin:/usr/sbin`, and `TERM=xterm-256color`. If you already have an older cached initrd, run `rm -f .balloon-demo/initramfs.cpio.gz` once before `--fetch` to rebuild it (cached `.balloon-demo/busybox` is reused if present).

Or pass your own images:

```bash
./scripts/demo-linux-balloon.sh \
  --kernel /path/to/vmlinux \
  --initrd /path/to/initramfs.cpio.gz
```

Under the hood, the script launches:

```bash
./zig-out/bin/balloon \
  --kernel /path/to/vmlinux \
  --initrd /path/to/initramfs.cpio.gz \
  --memory 256 \
  --balloon 0 \
  --api-sock /tmp/balloon.sock \
  --cmdline "console=ttyS0 reboot=k panic=1 pci=off virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"
```

VirtIO MMIO v2 device map registered by that cmdline:

| Address | IRQ | Device | Backing |
|---|---|---|---|
| `0xd0000000` | `5` | `virtio-balloon` (`id=5`) | `madvise(MADV_DONTNEED)` reclaim |
| `0xd0001000` | `6` | `virtio-blk` (`id=2`) | `--disk <path>` (optional `--disk-ro`) |
| `0xd0002000` | `7` | `virtio-rng` (`id=4`) | Linux `getrandom(2)` |
| `0xd0003000` | `8` | `virtio-net` (`id=1`) | Linux TAP via `--tap <ifname>` |

Optional flags accepted by `balloon` (and `--cpus`, `--disk`, `--disk-ro`, `--jail` in the helper script): `--cpus <1..16>`, `--disk <path>`, `--disk-ro`, `--tap <ifname>`, `--jail`.

## 2. Live Control Over `--api-sock`

In a second host terminal while the guest shell is running:

```bash
# Inspect memory, balloon, block, rng, net, and serial counters
echo "status" | socat - UNIX-CONNECT:/tmp/balloon.sock

# Inflate by 64 MiB (target += 64 MiB, raises balloon IRQ 5)
echo "inflate 64" | socat - UNIX-CONNECT:/tmp/balloon.sock

# Deflate by 32 MiB (target -= 32 MiB, saturating at 0)
echo "deflate 32" | socat - UNIX-CONNECT:/tmp/balloon.sock

# Set exact target in MiB
echo "set 16" | socat - UNIX-CONNECT:/tmp/balloon.sock

# Save a BLNSNAP1 snapshot live
echo "snapshot vm.snap" | socat - UNIX-CONNECT:/tmp/balloon.sock

# Request clean shutdown
echo "quit" | socat - UNIX-CONNECT:/tmp/balloon.sock
```

Restore a saved snapshot later with:

```bash
./zig-out/bin/balloon --load-snapshot vm.snap
```

## 3. Verify Guest Memory & Host RSS Shrink

1. **Inside the guest BusyBox shell**, note baseline memory and touch pages if you want a clear RSS delta:

   ```sh
   free -m
   # Optional: allocate & dirty ~100 MiB, then drop it so the balloon can reclaim touched pages
   dd if=/dev/zero of=/tmp/fill bs=1M count=100
   rm /tmp/fill
   ```

2. **On the host**, record `balloon` RSS (`VmRSS` / `RSS` in KiB):

   ```bash
   PID=$(pgrep -n balloon)
   ps -o pid,rss,vsz,comm -p "$PID"
   ```

3. **Inflate the balloon by 64 MiB** and check `status`:

   ```bash
   echo "inflate 64" | socat - UNIX-CONNECT:/tmp/balloon.sock
   echo "status"     | socat - UNIX-CONNECT:/tmp/balloon.sock
   ```

   Expect `balloon_target_pages` and `balloon_actual_pages` to advance toward `16384` (64 MiB / 4 KiB), and `inflated_pages` / `reclaim_calls` to increment as `balloon` calls `madvise(MADV_DONTNEED)`.

4. **Re-check both sides**:
   - Inside the guest: `free -m` reports roughly 64 MiB less available/total usable RAM (depending on kernel balloon reporting).
   - On the host: `ps -o pid,rss,vsz,comm -p "$PID"` shows `RSS` drop as reclaimed guest pages are released back to the host kernel.

5. **Deflate and verify recovery**:

   ```bash
   echo "deflate 64" | socat - UNIX-CONNECT:/tmp/balloon.sock
   ```

   Re-run `free -m` in the guest and confirm the memory returns.

## 4. Building & Testing Duke (`balloon --limine`)

[Duke](https://github.com/JackFurton/who-would-build-a-kernel-in-java) is a higher-half x86_64 kernel written in Java and compiled AOT by `dukec` to a Limine v6 `kernel.elf`.

Building `build/kernel.elf` requires **JDK 25**, `make`, and `git` (you do **not** need QEMU or OVMF just to test under `balloon`):

```bash
git clone https://github.com/JackFurton/who-would-build-a-kernel-in-java.git
cd who-would-build-a-kernel-in-java
make build/kernel.elf
```

Then boot it in `balloon` from this repository:

```bash
./zig-out/bin/balloon \
  --limine /path/to/who-would-build-a-kernel-in-java/build/kernel.elf \
  --memory 256
```

`balloon` maps the higher-half kernel (`virt=0xFFFF_FFFF_8000_0000` -> `phys=0x0020_0000`) and HHDM (`0xFFFF_8000_0000_0000`), patches Duke's Limine v6 request slots in headless serial mode (`fb=0`), and prints the scan summary before running:

```text
[balloon] limine scan: base_rev=... hhdm=... memmap=... exec_addr=... fb=... rsdp=... mp=...
```
