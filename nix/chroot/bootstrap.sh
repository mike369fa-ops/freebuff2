#!/bin/sh
# bootstrap.sh — staged bootstrap inside the clean freebuff2 chroot.
#
#   /bootstrap/bootstrap.sh [all|stage0|stage1|tinycc|mes]
#
# all     = init + stage0 + stage1 + build TinyCC from source with seed tcc
# stage0  = static Nix busybox rescue environment
# stage1  = static bash + seed tcc + seed make + verified sources, hello build
# tinycc  = rebuild TinyCC from /src with seed tcc and compile hello again
# mes     = extract GNU Mes; configure/build only if Guile + Nyacc exist (optional)
set -eu
umask 022

log() { printf '[bootstrap] %s\n' "$*"; }
die() { printf '[bootstrap] ERROR: %s\n' "$*" >&2; exit 1; }

. /bootstrap/env.sh

init_root() {
  mkdir -p /dev /proc /sys /tmp /root /build /bootstrap/out
  chmod 1777 /tmp
  if [ "$(id -u)" = "0" ]; then
    for spec in "null c 1 3" "zero c 1 5" "full c 1 7" \
                "random c 1 8" "urandom c 1 9" "tty c 5 0"; do
      set -- $spec
      [ -e "/dev/$1" ] || mknod "/dev/$1" "$2" "$3" "$4" 2>/dev/null || true
    done
  fi
}

stage0() {
  log "stage0: static Nix busybox rescue shell"
  [ -x /bin/busybox ] || die "/bin/busybox missing"
  /bin/busybox true || die "/bin/busybox does not execute"
  log "stage0: $(/bin/busybox | head -1)"
}

stage1() {
  log "stage1: Nix-built seed shell, compiler, make, and source archives"
  [ -x /bin/bash ] || die "/bin/bash missing"
  [ -x /bootstrap/bin/tcc ] || die "/bootstrap/bin/tcc missing"
  [ -x /bootstrap/bin/make ] || die "/bootstrap/bin/make missing"

  /bin/bash --version | head -1
  /bootstrap/bin/tcc -v 2>&1 | head -1
  /bootstrap/bin/make --version | head -1

  (cd /src && sha256sum -c SHA256SUMS >/dev/null) \
    || die "source checksum verification failed"
  log "stage1: $(ls /src/*.tar.* | wc -l) source archives verified"

  cat > /build/hello.c <<'EOF'
#include <stdio.h>
int main(void) {
    puts("bootstrap hello from chroot");
    return 0;
}
EOF

  tcc -o /build/hello-seed /build/hello.c
  /build/hello-seed | grep -q "bootstrap hello from chroot" \
    || die "seed tcc hello failed"
  log "stage1: seed tcc compiled and ran hello"
}

stage_tinycc() {
  log "stage2: building TinyCC from source with seed tcc"
  rm -rf /build/tinycc /bootstrap/out/tcc
  mkdir -p /build/tinycc
  tar -xf /src/tinycc-3dc99db.tar.gz -C /build/tinycc
  cd /build/tinycc

  # The rebuilt compiler must know the same Nix glibc/loader paths that the
  # seed tcc closure carries inside this chroot.
  tcc_prefix=/bootstrap/out/tcc
  glibc_inc=$(ls -d /nix/store/*-glibc-*-dev/include | head -1)
  glibc_lib=$(ls -d /nix/store/*-glibc-[0-9]*/lib | head -1)
  elfinterp=$(ls "$glibc_lib"/ld-linux-*.so.* | head -1)
  seed_tcc_inc=$(ls -d /nix/store/*-tcc-*-lib/lib/tcc/include | head -1)
  [ -n "$glibc_inc" ] && [ -n "$glibc_lib" ] && [ -n "$elfinterp" ] \
    || die "could not locate glibc include/lib/ld.so under /nix/store"

  sysincludes="$tcc_prefix/lib/tcc/include:$glibc_inc"
  [ -n "$seed_tcc_inc" ] && sysincludes="$tcc_prefix/lib/tcc/include:$seed_tcc_inc:$glibc_inc"

  ./configure --prefix="$tcc_prefix" --cc=tcc \
    --sysincludepaths="$sysincludes" \
    --libpaths="$tcc_prefix/lib/tcc:$tcc_prefix/lib:$glibc_lib" \
    --crtprefix="$glibc_lib" \
    --elfinterp="$elfinterp" \
    >/tmp/tcc-configure.log 2>&1 \
    || { tail -30 /tmp/tcc-configure.log >&2; die "tinycc configure failed"; }
  make >/tmp/tcc-build.log 2>&1 \
    || { tail -40 /tmp/tcc-build.log >&2; die "tinycc build failed"; }
  make install >/tmp/tcc-install.log 2>&1 \
    || { tail -30 /tmp/tcc-install.log >&2; die "tinycc install failed"; }

  /bootstrap/out/tcc/bin/tcc -o /build/hello-bootstrap /build/hello.c
  /build/hello-bootstrap | grep -q "bootstrap hello from chroot" \
    || die "rebuilt tcc hello failed"
  log "stage2: rebuilt TinyCC compiled and ran hello"
}

stage_mes() {
  log "stage3: extracting GNU Mes 0.27.1 source"
  rm -rf /build/mes-0.27.1
  tar -xzf /src/mes-0.27.1.tar.gz -C /build
  if ! command -v guile >/dev/null 2>&1; then
    log "stage3: /build/mes-0.27.1 ready; GNU Mes configure requires Guile + Nyacc"
    log "stage3: those are not part of this minimal seed, so building Mes is skipped"
    return 0
  fi
  cd /build/mes-0.27.1

  ./configure --prefix=/bootstrap/out/mes --cc=tcc \
    >/tmp/mes-configure.log 2>&1 \
    || { tail -40 /tmp/mes-configure.log >&2; die "mes configure failed"; }
  make >/tmp/mes-build.log 2>&1 \
    || { tail -60 /tmp/mes-build.log >&2; die "mes build failed"; }
  log "stage3: GNU Mes built under /build/mes-0.27.1"
}

[ "$#" -gt 0 ] || set -- all
for cmd in "$@"; do
  case "$cmd" in
    all)
      init_root
      stage0
      stage1
      stage_tinycc
      ;;
    init)
      init_root
      ;;
    stage0)
      init_root
      stage0
      ;;
    stage1)
      init_root
      stage0
      stage1
      ;;
    tinycc)
      init_root
      stage0
      stage1
      stage_tinycc
      ;;
    mes)
      init_root
      stage0
      stage1
      stage_mes
      ;;
    *)
      die "usage: $0 [all|init|stage0|stage1|tinycc|mes]"
      ;;
  esac
done
