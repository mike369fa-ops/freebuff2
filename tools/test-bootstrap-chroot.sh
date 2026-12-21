#!/usr/bin/env bash
# test-bootstrap-chroot.sh — build (or accept) the bootstrap tar.zst, extract
# it under /mnt/data3, and run the bootstrap stages inside a real chroot.
#
#   tools/test-bootstrap-chroot.sh [bundle.tar.zst]
#
# Env: BOOTSTRAP_TEST_BASE (default /mnt/data3/kant/bootstrap-test),
#      KEEP_ROOTFS=1 to keep the extracted rootfs after success.
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
VERSION=$(python3 - "$REPO/Cargo.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^version\s*=\s*"([^"]+)"', text, re.M)
print(m.group(1) if m else "0.0.0")
PY
)

BASE=${BOOTSTRAP_TEST_BASE:-/mnt/data3/kant/bootstrap-test}
mkdir -p "$BASE"

if [ "$#" -ge 1 ] && [ -f "$1" ]; then
  BUNDLE=$1
else
  BUNDLE=$(nix build --impure --no-link --print-out-paths \
    -f "$REPO/nix/bootstrap.nix" --argstr version "$VERSION" | tail -1)
fi
[ -f "$BUNDLE" ] || { echo "test-bootstrap-chroot: no bundle at $BUNDLE" >&2; exit 1; }
echo "== bundle: $BUNDLE ($(stat -c %s "$BUNDLE") bytes)"

ROOT=$(mktemp -d "$BASE/rootfs.XXXXXX")
cleanup() {
  sudo -n umount -l "$ROOT/proc" 2>/dev/null || true
  sudo -n umount -l "$ROOT/sys" 2>/dev/null || true
  if [ "${KEEP_ROOTFS:-0}" = "1" ]; then
    echo "== kept rootfs: $ROOT"
  else
    sudo -n rm -rf "$ROOT"
  fi
}
trap cleanup EXIT

echo "== extracting to $ROOT"
zstd -dc "$BUNDLE" | tar -xf - -C "$ROOT"

echo "== chroot: /bootstrap/bootstrap.sh all"
sudo -n chroot "$ROOT" /bin/sh /bootstrap/bootstrap.sh all

echo "== chroot: /bootstrap/verify.sh"
sudo -n chroot "$ROOT" /bin/sh /bootstrap/verify.sh
