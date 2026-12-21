#!/usr/bin/env bash
# Stage the Rust/WASM browser chat assets and the published artifact registry
# (native binary, WASM core, zos plugin, git archive/bundle, Nix files, chat
# rooms, and the central aggregator) into cloudflare/assets/ for
# `wrangler deploy`. Generated outputs are ignored by git; sources live in the
# repo and are built by tools/build-wasm.sh + cargo.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [ ! -f assets/ipfs-core.wasm ]; then
  echo "stage-cloudflare: assets/ipfs-core.wasm missing; run tools/build-wasm.sh first" >&2
  exit 1
fi

mkdir -p cloudflare/assets/files cloudflare/assets/nix
cp assets/chat.html cloudflare/assets/chat.html
cp assets/chat.js cloudflare/assets/chat.js
cp assets/ipfs-core.wasm cloudflare/assets/ipfs-core.wasm
if [ ! -f cloudflare/assets/files/.gitkeep ]; then
  touch cloudflare/assets/files/.gitkeep
fi

PUBLIC_BASE="${PUBLIC_BASE:-https://freebuff2-ipfs-public.purple-fire-b881.workers.dev}"
IPFS_URL="${IPFS_URL:-http://127.0.0.1:8094}"
export PUBLIC_BASE IPFS_URL
python3 "$ROOT/tools/build-artifact-registry.py" \
  --root "$ROOT" \
  --assets "$ROOT/cloudflare/assets" \
  --public-base "$PUBLIC_BASE"

echo "staged cloudflare/assets/: chat.html chat.js ipfs-core.wasm ($(stat -c %s assets/ipfs-core.wasm) bytes) + artifact registry" >&2
