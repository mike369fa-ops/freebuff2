#!/usr/bin/env bash
# publish-bootstrap.sh — build the Nix chroot bootstrap bundle, test it in a
# real chroot, age-encrypt it, split it into Worker-sized chunks, and publish
# the encrypted chunks + manifest to kant-ipfs and the ipfs-public Worker.
#
#   tools/publish-bootstrap.sh [--skip-chroot-test]
#
# Env: IPFS_URL (default http://127.0.0.1:8094),
#      IPFS_PUBLIC_ROOT (default /mnt/data3/kant/ipfs-public),
#      IPFS_PUBLIC_BASE (default https://ipfs-public.jmikedupont2.workers.dev),
#      KANT_SOPS_REGISTRY, SOPS_AGE_KEY_FILE, AGE_RECIPIENT,
#      BOOTSTRAP_CHUNK_BYTES (default 20M), PUBLISH_OUT,
#      BOOTSTRAP_TEST_BASE.
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${PUBLISH_OUT:-$REPO/publish/bootstrap}
VERSION=$(python3 - "$REPO/Cargo.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^version\s*=\s*"([^"]+)"', text, re.M)
print(m.group(1) if m else "0.0.0")
PY
)
NAME=freebuff2-bootstrap

IPFS_URL=${IPFS_URL:-http://127.0.0.1:8094}
PUBLIC_BASE=${IPFS_PUBLIC_BASE:-https://ipfs-public.jmikedupont2.workers.dev}
CF_ROOT=${IPFS_PUBLIC_ROOT:-/mnt/data3/kant/ipfs-public}
CF="$CF_ROOT/cf"
SOPS_REGISTRY=${KANT_SOPS_REGISTRY:-/mnt/data1/kant/pastebin/.sops/registry.sops.yaml}
AGE_KEY=${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}
CHUNK_BYTES=${BOOTSTRAP_CHUNK_BYTES:-20M}
export SOPS_AGE_KEY_FILE="$AGE_KEY"

SKIP_TEST=0
case "${1:-}" in
  --skip-chroot-test) SKIP_TEST=1 ;;
  "") ;;
  *) echo "usage: $0 [--skip-chroot-test]" >&2; exit 2 ;;
esac

say() { printf '%s\n' "$*" >&2; }
need() { command -v "$1" >/dev/null 2>&1 || { say "publish-bootstrap: missing $1"; exit 1; }; }
for tool in curl jq python3 sha256sum git nix age age-keygen zstd split sops; do need "$tool"; done
need wrangler

mkdir -p "$OUT"

say "== freebuff2 bootstrap ${VERSION}: Nix build"
NIX_LOG="$OUT/nix-build.log"
if ! nix build --impure --no-link --print-out-paths \
      -f "$REPO/nix/bootstrap.nix" --argstr version "$VERSION" \
      >"$OUT/nix-output.txt" 2>"$NIX_LOG"; then
  tail -40 "$NIX_LOG" >&2
  say "publish-bootstrap: nix build failed"
  exit 1
fi
NIX_BUNDLE=$(tail -1 "$OUT/nix-output.txt")
[ -f "$NIX_BUNDLE" ] || { say "publish-bootstrap: nix output is not a file: $NIX_BUNDLE"; exit 1; }
say "  $NIX_BUNDLE ($(stat -c %s "$NIX_BUNDLE") bytes)"

if [ "$SKIP_TEST" -eq 0 ]; then
  say "== chroot test"
  "$REPO/tools/test-bootstrap-chroot.sh" "$NIX_BUNDLE"
else
  say "== chroot test skipped"
fi

PLAIN_NAME="${NAME}-${VERSION}.tar.zst"
PLAIN="$OUT/$PLAIN_NAME"
install -m 644 "$NIX_BUNDLE" "$PLAIN"
PLAIN_BYTES=$(stat -c %s "$PLAIN")
PLAIN_SHA=$(sha256sum "$PLAIN" | cut -d' ' -f1)

RECIPIENT=${AGE_RECIPIENT:-$(age-keygen -y "$AGE_KEY" | tr -d '\r\n')}
[ -n "$RECIPIENT" ] || { say "publish-bootstrap: empty age recipient"; exit 1; }

say "== age encryption"
AGE_NAME="${NAME}-${VERSION}.tar.zst.age"
AGE_FILE="$OUT/$AGE_NAME"
rm -f "$AGE_FILE"
age -r "$RECIPIENT" -o "$AGE_FILE" "$PLAIN"
AGE_BYTES=$(stat -c %s "$AGE_FILE")
AGE_SHA=$(sha256sum "$AGE_FILE" | cut -d' ' -f1)
say "  recipient $RECIPIENT"
say "  $AGE_NAME ($AGE_BYTES bytes, sha256 $AGE_SHA)"

CHUNK_DIR="$OUT/chunks"
rm -rf "$CHUNK_DIR"
mkdir -p "$CHUNK_DIR"
CHUNK_PREFIX="$CHUNK_DIR/${NAME}-${VERSION}.tar.zst.age.part-"
split -b "$CHUNK_BYTES" -d -a 3 "$AGE_FILE" "$CHUNK_PREFIX"
mapfile -t CHUNK_FILES < <(find "$CHUNK_DIR" -maxdepth 1 -type f -name '*.part-*' | sort)
[ "${#CHUNK_FILES[@]}" -gt 0 ] || { say "publish-bootstrap: split produced no chunks"; exit 1; }
say "== ${#CHUNK_FILES[@]} encrypted chunks (split -b $CHUNK_BYTES)"

ipfs_add() {
  local file="$1"
  local answer cid
  answer=$(curl -fsS -m 300 -X POST --data-binary @"$file" "$IPFS_URL/api/ipfs/add")
  cid=$(printf '%s' "$answer" | jq -r '.cid // .Cid // .Hash // empty')
  [ -n "$cid" ] || { say "publish-bootstrap: ipfs add returned no cid: $answer"; exit 1; }
  printf '%s\n' "$cid"
}

worker_put() {
  local cid="$1" file="$2" label="$3" mime="$4" idx="${5:-0}"
  local bytes sha now
  bytes=$(stat -c %s "$file")
  sha=$(sha256sum "$file" | cut -d' ' -f1)
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  install -m 644 "$file" "$CF_ROOT/files/$cid"
  install -m 644 "$file" "$CF/assets/files/$cid"
  python3 - "$CF/assets/manifest.json" "$cid" "$bytes" "$sha" "$mime" <<'PY'
import json, os, sys
path, cid, size, sha, mime = sys.argv[1:6]
with open(path, encoding="utf-8") as f:
    manifest = json.load(f)
manifest[cid] = {"bytes": int(size), "sha256": sha, "type": mime}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(manifest, f, separators=(",", ":"), sort_keys=True)
os.replace(tmp, path)
PY
  if ! grep -q "^${cid}	" "$CF_ROOT/public.tsv" 2>/dev/null; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$cid" "$bytes" "$sha" "$label" "freebuff2-bootstrap" "$idx" "$mime" "$now" "" >> "$CF_ROOT/public.tsv"
  fi
}

LAST_CID=""
publish_file() {
  local file="$1" label="$2" mime="$3" idx="${4:-0}"
  local cid
  cid=$(ipfs_add "$file")
  LAST_CID=$cid
  worker_put "$cid" "$file" "$label" "$mime" "$idx"
  PUBLISHED_IPFS+=("$cid|$label|$file|$mime")
  say "  $label -> $cid ($(stat -c %s "$file") bytes)"
}

deploy_worker() {
  local token account wrangler
  token=$(sops -d --extract '["cloudflare"]["api_token"]' "$SOPS_REGISTRY")
  account=$(sops -d --extract '["cloudflare"]["account_id"]' "$SOPS_REGISTRY")
  wrangler=$(command -v wrangler)
  ( cd "$CF" && CLOUDFLARE_API_TOKEN="$token" CLOUDFLARE_ACCOUNT_ID="$account" \
      "$wrangler" deploy --config wrangler.toml )
}

verify_public() {
  local cid="$1" file="$2"
  local url="$PUBLIC_BASE/ipfs/$cid"
  local want got
  want=$(sha256sum "$file" | cut -d' ' -f1)
  for _ in 1 2 3 4 5 6; do
    got=$(curl -fsS -m 60 "$url" 2>/dev/null | sha256sum | cut -d' ' -f1 || true)
    [ "$got" = "$want" ] && { say "  OK   $url"; return 0; }
    sleep 4
  done
  say "publish-bootstrap: $url did not verify (want $want, got ${got:-none})"
  return 1
}

PUBLISHED_IPFS=()
say "== IPFS + ipfs-public Worker (encrypted chunks)"
declare -a CHUNK_RECORDS=()
idx=0
for f in "${CHUNK_FILES[@]}"; do
  base=$(basename "$f")
  publish_file "$f" "$base" "application/octet-stream" "$idx"
  bytes=$(stat -c %s "$f")
  sha=$(sha256sum "$f" | cut -d' ' -f1)
  CHUNK_RECORDS+=("$LAST_CID|$base|$bytes|$sha|$f")
  idx=$((idx + 1))
done

MANIFEST="$OUT/${NAME}-${VERSION}.manifest.json"
python3 - "$MANIFEST" "$NAME" "$VERSION" "$RECIPIENT" \
  "$PLAIN_NAME" "$PLAIN_BYTES" "$PLAIN_SHA" \
  "$AGE_NAME" "$AGE_BYTES" "$AGE_SHA" \
  "$CHUNK_BYTES" "$PUBLIC_BASE" "${CHUNK_RECORDS[@]}" <<'PY'
import json, os, sys, time
out, name, version, recipient = sys.argv[1:5]
pname, pbytes, psha = sys.argv[5:8]
aname, abytes, asha = sys.argv[8:11]
chunk_bytes, base = sys.argv[11:13]
records = sys.argv[13:]
chunks = []
for rec in records:
    cid, cname, cbytes, csha, _file = rec.split("|", 4)
    chunks.append({
        "index": len(chunks),
        "name": cname,
        "cid": cid,
        "bytes": int(cbytes),
        "sha256": csha,
        "url": f"{base}/ipfs/{cid}",
    })
doc = {
    "name": name,
    "version": version,
    "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "encrypted": True,
    "encryption": {
        "scheme": "age",
        "recipient": recipient,
        "private_key_hint": "use the age key at SOPS_AGE_KEY_FILE (~/.config/sops/age/keys.txt on the publisher)",
    },
    "plaintext": {"name": pname, "bytes": int(pbytes), "sha256": psha},
    "ciphertext": {"name": aname, "bytes": int(abytes), "sha256": asha},
    "chunk_bytes_setting": chunk_bytes,
    "chunks": chunks,
    "reassemble": "cat chunks in order > bundle.age && age -d -i <keys.txt> bundle.age | zstd -dc | tar -xf - -C rootfs",
    "contents": "Nix-built static busybox/bash + TinyCC seed + GNU make + source archives (GNU Mes, TinyCC, coreutils, bash, make, musl, binutils, glibc, gcc and userland); see /src/BOOTSTRAP-SOURCES.txt in the archive",
    "github": "https://github.com/jmikedupont2/freebuff2",
}
tmp = out + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
os.replace(tmp, out)
PY

publish_file "$MANIFEST" "${NAME}-${VERSION}.manifest.json" "application/json" "manifest"
MANIFEST_CID=$LAST_CID
MANIFEST_BYTES=$(stat -c %s "$MANIFEST")
MANIFEST_SHA=$(sha256sum "$MANIFEST" | cut -d' ' -f1)

say "== deploy ipfs-public Worker"
deploy_worker || { say "publish-bootstrap: wrangler deploy failed"; exit 1; }

say "== verify public chunks + manifest"
for rec in "${PUBLISHED_IPFS[@]}"; do
  IFS='|' read -r cid label file mime <<< "$rec"
  verify_public "$cid" "$file"
done

say "== roundtrip: reassemble public chunks, age decrypt, compare plaintext"
ROUNDTRIP="$OUT/roundtrip.age"
: > "$ROUNDTRIP"
for rec in "${CHUNK_RECORDS[@]}"; do
  IFS='|' read -r cid cname cbytes csha _file <<< "$rec"
  curl -fsS -m 120 "$PUBLIC_BASE/ipfs/$cid" >> "$ROUNDTRIP"
done
GOT_AGE_SHA=$(sha256sum "$ROUNDTRIP" | cut -d' ' -f1)
[ "$GOT_AGE_SHA" = "$AGE_SHA" ] || { say "publish-bootstrap: reassembled ciphertext sha mismatch"; exit 1; }
GOT_PLAIN_SHA=$(age -d -i "$AGE_KEY" "$ROUNDTRIP" | sha256sum | cut -d' ' -f1)
[ "$GOT_PLAIN_SHA" = "$PLAIN_SHA" ] || { say "publish-bootstrap: decrypted plaintext sha mismatch"; exit 1; }
age -d -i "$AGE_KEY" "$ROUNDTRIP" | zstd -dc | tar -tf - > "$OUT/roundtrip.list"
grep -q '^\./bootstrap/bootstrap.sh$' "$OUT/roundtrip.list" \
  || { say "publish-bootstrap: decrypted archive missing bootstrap.sh"; exit 1; }
rm -f "$ROUNDTRIP"
say "  roundtrip OK ($(wc -l < "$OUT/roundtrip.list") tar entries)"

python3 - "$REPO/publish/bootstrap-latest.json" "$MANIFEST" \
  "$MANIFEST_CID" "$MANIFEST_BYTES" "$MANIFEST_SHA" "$PUBLIC_BASE" "$NIX_BUNDLE" <<'PY'
import json, os, sys
dest, manifest_path, mcid, mbytes, msha, base, nix_out = sys.argv[1:8]
with open(manifest_path, encoding="utf-8") as f:
    doc = json.load(f)
doc["manifest"] = {
    "name": os.path.basename(manifest_path),
    "cid": mcid,
    "bytes": int(mbytes),
    "sha256": msha,
    "url": f"{base}/ipfs/{mcid}",
}
doc["nix_output"] = nix_out
os.makedirs(os.path.dirname(dest), exist_ok=True)
tmp = dest + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
os.replace(tmp, dest)
PY
say "wrote publish/bootstrap-latest.json"
