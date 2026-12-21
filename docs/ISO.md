# Distribution disk — bootable live ISO

`nix/bootstrap.nix` has a third mode, `iso`, that builds
`freebuff2-distribution-<version>.iso`: a BIOS/El Torito bootable live disk
containing the Nix-built bootstrap rootfs (as the initramfs), the Linux kernel,
the development tree, and all bootstrap sources.

## What is on the ISO

| Path | Contents |
|---|---|
| `/boot/vmlinuz` | Nix kernel (`pkgs.linuxPackages.kernel`, 6.18.68) |
| `/boot/initrd.img` | gzip cpio initramfs = the bootstrap rootfs + `/develop` + `/init` |
| `/boot/isolinux/` | syslinux `isolinux.bin`, `ldlinux.c32`, `isolinux.cfg` |
| `/develop/` | repo tools, docs, `nix/bootstrap.nix`, `src/`, `assets/`, `README.md`, `Cargo.toml`, and `publish/*-latest.json` manifests |
| `/README-DISK.txt` | boot/layout/use instructions |

Inside the booted live system the same tree is available:

- `/bin/busybox`, `/bin/bash`, `/bootstrap/bin/{tcc,make}` — runnable seed stack
- `/src/*.tar.*` + `SHA256SUMS` — all 19 source packages
- `/bootstrap/bootstrap.sh` and `/bootstrap/verify.sh` — chroot-tested stages
- `/develop/` — development tooling and docs
- `/bootstrap/env.sh` sets `PATH=/bootstrap/bin:/bin`, `CC=tcc`

The initramfs is a gzip cpio archive, so host-side inspection/extraction is:

```bash
gzip -dc /boot/initrd.img | cpio -idmv
```

## Build and check

```bash
# build the ISO with Nix
nix build --impure --no-link --print-out-paths \
  -f nix/bootstrap.nix --argstr version 0.1.0 --argstr mode iso

# inspect ISO contents and El Torito boot record (xorriso from Nix)
XORRISO=$(nix eval --raw nixpkgs#xorriso.outPath)/bin/xorriso
$XORRISO -indev publish/iso/freebuff2-distribution-0.1.0.iso -find / -maxdepth 3 -type f
$XORRISO -indev publish/iso/freebuff2-distribution-0.1.0.iso -report_el_torito plain
```

Boot in QEMU (BIOS, serial console):

```bash
qemu-system-x86_64 -m 1024 -cdrom freebuff2-distribution-0.1.0.iso \
  -boot d -nographic
```

The init spawns interactive shells on `/dev/tty1` and `/dev/ttyS0`; over
`-nographic`, use the serial shell. Run:

```sh
/bootstrap/verify.sh
/bootstrap/bootstrap.sh all
```

## Encrypt and publish

```bash
tools/publish-iso.sh
```

The script builds the ISO, checks its file list and El Torito record with
xorriso, age-encrypts the ISO to the shared recipient, splits the ciphertext
with `split -b 20M`, publishes all chunks + manifest to `kant-ipfs` and the
`ipfs-public` Worker, verifies every public chunk, and verifies a public
reassembly/decryption roundtrip against the local ISO SHA-256. The release
record is committed as `publish/iso-latest.json`.

## Limits (first disk)

- BIOS/El Torito boot via syslinux; UEFI boot is not yet included.
- The live rootfs is a RAM initramfs (~270 MB uncompressed); use at least
  512 MB RAM (QEMU example uses 1024 MB).
- Seeded development compiler is TinyCC; GCC/glibc/binutils sources are on
  the disk for a later bootstrap stage.
