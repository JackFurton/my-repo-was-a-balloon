# Persistent Alpine Linux Rootfs (`virtio-blk` ext4)

Boot a persistent Alpine Linux ext4 root filesystem on `balloon`'s `virtio-blk` MMIO device (`0xd0001000`, IRQ `6`) without requiring host root privileges to build the image.

## Prerequisites

- Host Linux with `/dev/kvm` access (`sudo usermod -aG kvm $USER`, then re-login or `newgrp kvm`).
- `e2fsprogs` (`mke2fs` supporting `-d <root-directory>`, checked on `PATH`, `/sbin`, and `/usr/sbin`).
  - Optional: `fakeroot` so extracted rootfs files preserve UID/GID `0:0` and setuid bits without `sudo`.
- `curl`, `tar`, and `gzip`.
- `balloon` built with `zig build` (`./zig-out/bin/balloon`).
- An uncompressed x86_64 ELF64 `vmlinux` kernel (for example, fetch `.balloon-demo/vmlinux` once with `./scripts/demo-linux-balloon.sh --fetch`).

## 1. Build the Alpine ext4 Image

```bash
./scripts/make-alpine-rootfs.sh --fetch
```

This downloads the Alpine `3.20` x86_64 minirootfs tarball (override with `--alpine-version` or `ALPINE_URL`), configures guest files, and creates `.balloon-demo/alpine-rootfs.ext4` (default `256` MiB sparse ext4):

- `/etc/fstab` — mounts `/` (`rw,relatime`), `/proc`, `/sys`, `/dev/pts`, and `/dev/shm`
- `/etc/hostname` — `balloon`
- `/etc/resolv.conf` — `nameserver 1.1.1.1`
- `/etc/network/interfaces` — loopback + static `eth0` (`172.16.0.2/30`, gateway `172.16.0.1`)
- `/etc/inittab` — mounts virtual filesystems, brings up `eth0` if present, and spawns an autologin root shell on `ttyS0`

Useful flags:

```bash
./scripts/make-alpine-rootfs.sh \
  --fetch \
  --dir .balloon-demo \
  --size-mb 512 \
  --alpine-version 3.20 \
  --out .balloon-demo/alpine-rootfs.ext4
```

Existing images are never overwritten unless you pass `--force`.

## 2. Boot from `virtio-blk`

```bash
./scripts/make-alpine-rootfs.sh --boot --memory 256 --cpus 2
```

Or invoke `balloon` directly with all four `virtio_mmio` device registrations:

```bash
./zig-out/bin/balloon \
  --kernel .balloon-demo/vmlinux \
  --disk .balloon-demo/alpine-rootfs.ext4 \
  --memory 256 \
  --cpus 2 \
  --api-sock /tmp/balloon.sock \
  --cmdline "console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda rw rootwait init=/sbin/init virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"
```

## 3. Verify Write Persistence Across Restarts

Inside the guest shell:

```sh
touch /root/persist-test
echo "hello from virtio-blk" > /root/persist-test
poweroff -f
```

Reboot the same image from the host:

```bash
./scripts/make-alpine-rootfs.sh --boot --memory 256
```

Verify the file survived the restart:

```sh
ls -la /root/persist-test
cat /root/persist-test
```

## 4. Install Packages with `apk add` over `tap0`

Set up host TAP + NAT (see [docs/networking.md](networking.md)):

```bash
sudo ./scripts/setup-net.sh up
```

Boot the Alpine rootfs with `--tap tap0`:

```bash
./scripts/make-alpine-rootfs.sh --boot --tap tap0 --memory 256
```

Because `/etc/network/interfaces` and `/etc/resolv.conf` are pre-populated, `eth0` comes up automatically as `172.16.0.2/30` via `172.16.0.1`. Inside the guest:

```sh
apk update
apk add curl htop
```

After `poweroff -f` and a reboot, installed packages remain on `/dev/vda`. Tear down host networking when finished with `sudo ./scripts/setup-net.sh down`.

## 5. Read-Only Mode (`--disk-ro`)

Attach the image read-only (`VIRTIO_BLK_F_RO` advertised on `virtio-blk`, `ro` passed on the kernel command line):

```bash
./scripts/make-alpine-rootfs.sh --boot --disk-ro
```

Or directly with `balloon`:

```bash
./zig-out/bin/balloon \
  --kernel .balloon-demo/vmlinux \
  --disk .balloon-demo/alpine-rootfs.ext4 \
  --disk-ro \
  --memory 256 \
  --cmdline "console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda ro rootwait init=/sbin/init virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"
```

Inside the guest, `touch /root/should-fail` fails with `Read-only file system`, leaving the underlying image unchanged.
