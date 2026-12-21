#!/usr/bin/env bash
# Seed the central aggregator room and each artifact chat room with an initial
# witnessed registry message. Existing rooms with lines are left untouched.
#
#   tools/seed-artifact-rooms.sh [cloudflare/assets/artifacts.json]
#
# Env: PUBLIC_BASE (default kant Worker URL), IPFS_PUBLIC_BIN (default
# target/release/ipfs-public).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE="${PUBLIC_BASE:-https://freebuff2-ipfs-public.purple-fire-b881.workers.dev}"
BASE="${BASE%/}"
MANIFEST="${1:-$ROOT/cloudflare/assets/artifacts.json}"
BIN="${IPFS_PUBLIC_BIN:-$ROOT/target/release/ipfs-public}"

[ -f "$MANIFEST" ] || { echo "seed-rooms: missing $MANIFEST" >&2; exit 1; }
[ -x "$BIN" ] || { echo "seed-rooms: missing executable $BIN" >&2; exit 1; }

seed_one() {
  local room="$1" sender="$2" message="$3" label="$4"
  local current count line response
  current=$(curl -fsS -m 20 "$BASE/relay/room/$room?cursor=0")
  count=$(printf '%s' "$current" | jq -r '(.lines // []) | length')
  if [ "$count" -gt 0 ]; then
    echo "room $label already has $count line(s): $room"
    return 0
  fi
  line=$("$BIN" encode "$room" "$sender" 1 "$message")
  response=$(curl -sS -m 20 -X POST -H 'content-type: text/plain' --data "$line" \
    "$BASE/relay/room/$room")
  if ! printf '%s' "$response" | jq -e '.ok == true' >/dev/null; then
    echo "seed-rooms: POST failed for $label room $room: $response" >&2
    return 1
  fi
  echo "seeded room $label: $room"
}

central_room=$(jq -r '.chat.aggregator.room' "$MANIFEST")
seed_one "$central_room" "registry" \
  "freebuff2 central aggregator — all binaries, Nix files, git files and chat rooms: $BASE/aggregator · registry: $BASE/artifacts.json" \
  "aggregator"

while IFS=$'\t' read -r id kind room ipfs_url nix_url; do
  [ -n "${id:-}" ] || continue
  seed_one "$room" "registry" \
    "freebuff2 artifact $id ($kind) — IPFS: $ipfs_url · Nix: $nix_url · aggregator: $BASE/aggregator" \
    "$id"
done < <(jq -r '.artifacts[] | [.id, .kind, .chat.room, .ipfs.url, .nix.url] | @tsv' "$MANIFEST")
