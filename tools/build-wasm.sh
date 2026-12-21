#!/usr/bin/env bash
# Build the shared Rust core for wasm32-unknown-unknown and install it as
# assets/ipfs-core.wasm so the native server can serve it to the browser client
# and both native and WASM consumers use the exact same protocol code.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if ! command -v cargo >/dev/null 2>&1; then
  for candidate in /nix/store/*-cargo-*/bin/cargo; do
    case "$candidate" in *auditable*) continue ;; esac
    if [ -x "$candidate" ]; then
      export PATH="$(dirname "$candidate"):$PATH"
      for rustc_wrap in /nix/store/*-rustc-wrapper-*/bin; do
        [ -x "$rustc_wrap/rustc" ] && export PATH="$rustc_wrap:$PATH"
      done
      break
    fi
  done
fi

cargo_bin="$(command -v cargo || true)"
if [ -z "$cargo_bin" ]; then
  echo "build-wasm: cargo not found on PATH or in /nix/store" >&2
  exit 1
fi

if [ -z "${CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_LINKER:-}" ]; then
  for candidate in /nix/store/*-lld-*/bin/wasm-ld; do
    if [ -x "$candidate" ]; then
      export PATH="$(dirname "$candidate"):$PATH"
      export CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_LINKER="$candidate"
      break
    fi
  done
fi
if ! command -v lld >/dev/null 2>&1 && [ -z "${CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_LINKER:-}" ]; then
  echo "build-wasm: no wasm linker found (install lld or set CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_LINKER)" >&2
  exit 1
fi

cd "$ROOT"
"$cargo_bin" build --manifest-path crates/ipfs-core/Cargo.toml \
  --target wasm32-unknown-unknown --release "$@"

wasm="crates/ipfs-core/target/wasm32-unknown-unknown/release/ipfs_core.wasm"
if [ ! -f "$wasm" ]; then
  echo "build-wasm: expected $wasm was not produced" >&2
  exit 1
fi
install -m 644 "$wasm" assets/ipfs-core.wasm
echo "built $wasm -> assets/ipfs-core.wasm ($(stat -c %s assets/ipfs-core.wasm) bytes)"
sha256sum assets/ipfs-core.wasm
