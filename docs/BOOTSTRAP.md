# Bootstrap bundle — Nix-built, chroot-tested, encrypted and published to IPFS

`tools/publish-bootstrap.sh` builds a clean chroot root filesystem entirely
from Nix outputs, verifies it inside a real `chroot`, encrypts it with `age`,
splits the ciphertext into Cloudflare Worker-sized chunks, publishes the chunks
and a plaintext manifest to `kant-ipfs` + the `ipfs-public` Worker, and records
the result in `publish/bootstrap-latest.json`.

## What is in the bundle

Defined by `nix/bootstrap.nix` (uses the user's `nixpkgs` flake registry entry):

| Part | Source |
|---|---|
| `/bin/busybox` + applet symlinks | `pkgs.pkgsStatic.busybox` (static, stage0 rescue) |
| `/bin/bash` | `pkgs.pkgsStatic.bash` (static) |
| Seed C compiler | `pkgs.tinycc` (Nix closure under `/nix/store`, with glibc headers and `libtcc1`) |
| Seed make | `pkgs.gnumake` |
| Offline sources `/src/*.tar.*` | GNU Mes 0.27.1, TinyCC, coreutils, bash, make, musl, patch, tar, gzip, grep, sed, gawk, findutils, diffutils, xz, bzip2, binutils, glibc, gcc 14.4.0 — fetched via Nix |
| Chroot driver | `nix/chroot/{bootstrap.sh,verify.sh,env.sh,README}` |

The rootfs does not bind the host `/` or any host package store: only the
runtime closure of the seed tools is copied into `/nix/store` at the same
absolute paths, so the dynamic loader and TinyCC's compiled-in include/lib
paths resolve inside the chroot.

## Build and chroot test

```bash
# build the deterministic tar.zst with Nix
nix build --impure --no-link --print-out-paths -f nix/bootstrap.nix

# extract under /mnt/data3 and run stages in a real chroot (requires sudo)
tools/test-bootstrap-chroot.sh

# or test a specific built tar.zst
tools/test-bootstrap-chroot.sh /path/to/freebuff2-bootstrap-0.1.0.tar.zst
```

Inside the chroot:

```sh
/bin/sh /bootstrap/bootstrap.sh all   # stage0 + stage1 + rebuild TinyCC from source
/bin/sh /bootstrap/bootstrap.sh mes   # optional GNU Mes build attempt
/bin/sh /bootstrap/verify.sh          # sanity checks
```

Stages:

- `stage0` — static Nix busybox runs as the rescue environment.
- `stage1` — static bash, seed `tcc`, seed `make`; verifies `/src/SHA256SUMS`;
  compiles and runs `hello.c` with the seed TinyCC.
- `tinycc` — unpacks `/src/tinycc-3dc99db.tar.gz`, configures and builds
  TinyCC with the seed `tcc` into `/bootstrap/out/tcc`, and compiles/runs
  `hello.c` with the rebuilt compiler.
- `mes` — optional: extracts GNU Mes 0.27.1 in `/build`; `configure`/`make`
  are attempted with `tcc` only if Guile + Nyacc are available. The minimal
  seed does not bundle Guile/Nyacc, so by default this stage leaves the Mes
  source ready for a later stage.

## Encrypt and publish

```bash
tools/publish-bootstrap.sh                # includes chroot test before encryption
tools/publish-bootstrap.sh --skip-chroot-test
```

Encryption uses an `age` X25519 recipient derived from `SOPS_AGE_KEY_FILE`
(default `~/.config/sops/age/keys.txt`); override with `AGE_RECIPIENT` or
`SOPS_AGE_KEY_FILE`. The ciphertext is split with `split -b 20M` (override
`BOOTSTRAP_CHUNK_BYTES`), each chunk is added to `kant-ipfs` and copied into
`/mnt/data3/kant/ipfs-public/{files,cf/assets/files}/<cid>`, then the
`ipfs-public` Worker is deployed once with SOPS Cloudflare credentials.

The plaintext manifest (`freebuff2-bootstrap-<version>.manifest.json`) lists
each chunk's CID, byte size, SHA-256 and public URL, plus the age recipient,
plaintext/ciphertext SHA-256, and reassembly instructions. The same content
(plus manifest CID and Nix output path) is committed as
`publish/bootstrap-latest.json`.

## Reassemble and use directly

```bash
# download chunks in order from https://ipfs-public.jmikedupont2.workers.dev/ipfs/<cid>
cat chunk-000 chunk-001 ... > freebuff2-bootstrap.tar.zst.age
age -d -i ~/.config/sops/age/keys.txt freebuff2-bootstrap.tar.zst.age \
  | zstd -dc | tar -xf - -C rootfs
sudo chroot rootfs /bin/sh /bootstrap/bootstrap.sh all
```

The manifest is public metadata; the source archives and binaries exist on
IPFS only as age ciphertext, so decryption requires the matching private key.

## Individual packages for partners (source + runnable stack)

`tools/publish-bootstrap-packages.sh` publishes every part separately, each
individually age-encrypted to the same recipient, and records the result in
`publish/bootstrap-packages-latest.json`:

```bash
tools/publish-bootstrap-packages.sh
```

Package kinds in the package index manifest:

- `source` — one archive per dependency source: GNU Mes, TinyCC, coreutils,
  bash, make, musl, patch, tar, gzip, grep, sed, gawk, findutils, diffutils,
  xz, bzip2, binutils, glibc, gcc.
- `binary` — runnable Nix-built seed closures: static busybox (with applet
  symlinks), static bash, TinyCC closure with `/bootstrap/bin/tcc`, and GNU
  make closure with `/bootstrap/bin/make`.
- `support` — chroot scripts (`/bootstrap/{bootstrap.sh,verify.sh,env.sh,README}`)
  and `/etc/os-release`.

The package manifest also embeds a `full_stack` reference to the encrypted
all-in-one chroot bundle (`publish/bootstrap-latest.json`), so a partner can
either take individual packages or the complete prebuilt stack.

Each package has `plaintext` and `ciphertext` SHA-256/byte metadata plus an
ordered `chunks` list. If an encrypted package is <= 20 MiB it has one chunk;
larger packages (gcc, binutils, glibc) are split into multiple CIDs.

To share one source package with a partner, send the package name and the
package manifest URL (recorded as `manifest.url` in
`publish/bootstrap-packages-latest.json`). They download the manifest, select
the package entry, then:

```bash
# download package.chunks[*].url in index order, then:
cat chunk-000 chunk-001 ... > <file>.age
age -d -i <partner-age-key> <file>.age > <file>
```

For the runnable stack, extract the binary/support packages over a rootfs
root, extract the source packages under `/src`, and run:

```sh
chroot rootfs /bin/sh /bootstrap/bootstrap.sh all
chroot rootfs /bin/sh /bootstrap/verify.sh
```
