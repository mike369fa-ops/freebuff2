#!/usr/bin/env bash
# publish-public.sh — publish this repo's source to public IPFS (the
# ipfs-public Cloudflare Worker) and to the Nora cargo registry.
#
#   tools/publish-public.sh            all stages
#   tools/publish-public.sh ipfs       archive + IPFS + Worker only
#   tools/publish-public.sh nora       cargo publish to Nora + IPFS mirror
#
# What it does:
#   1. `git archive HEAD` -> deterministic publish/freebuff2-<version>.tar.gz
#   2. POST /api/ipfs/add to kant-ipfs (127.0.0.1:8094) -> CID
#   3. copy bytes into the ipfs-public Worker assets, update manifest.json and
#      public.tsv, `wrangler deploy` with SOPS Cloudflare credentials, verify
#   4. `cargo publish --registry nora --no-verify`, fetch the .crate from Nora,
#      publish that to IPFS/Worker too
#   5. write publish/latest.json
#
# Env: IPFS_URL (default http://127.0.0.1:8094),
#      IPFS_PUBLIC_ROOT (default /mnt/data3/kant/ipfs-public),
#      IPFS_PUBLIC_BASE (default https://ipfs-public.jmikedupont2.workers.dev),
#      KANT_SOPS_REGISTRY, SOPS_AGE_KEY_FILE, NORA_URL (default http://127.0.0.1:4000),
#      NORA_PUBLIC_URL (default https://solana.solfunmeme.com/nora),
#      CARGO (default: nix store cargo 1.99.1), PUBLISH_OUT.
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${PUBLISH_OUT:-$REPO/publish}
cd "$REPO"
mkdir -p "$OUT"

IPFS_URL=${IPFS_URL:-http://127.0.0.1:8094}
PUBLIC_BASE=${IPFS_PUBLIC_BASE:-https://ipfs-public.jmikedupont2.workers.dev}
CF_ROOT=${IPFS_PUBLIC_ROOT:-/mnt/data3/kant/ipfs-public}
CF="$CF_ROOT/cf"
SOPS_REGISTRY=${KANT_SOPS_REGISTRY:-/mnt/data1/kant/pastebin/.sops/registry.sops.yaml}
SOPS_AGE_KEY_FILE=${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}
NORA_URL=${NORA_URL:-http://127.0.0.1:4000}
NORA_PUBLIC_URL=${NORA_PUBLIC_URL:-https://solana.solfunmeme.com/nora}
export SOPS_AGE_KEY_FILE

say() { printf '%s\n' "$*" >&2; }

need() { command -v "$1" >/dev/null 2>&1 || { say "publish: missing $1"; exit 1; }; }
need curl; need jq; need python3; need sha256sum; need git

VERSION=$(python3 - "$REPO/Cargo.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^version\s*=\s*"([^"]+)"', text, re.M)
print(m.group(1) if m else "0.0.0")
PY
)
NAME=freebuff2

archive_source() {
  local dest="$OUT/${NAME}-${VERSION}.tar.gz"
  if ! git diff --quiet HEAD -- 2>/dev/null; then
    say "publish: working tree has uncommitted changes; archiving HEAD anyway"
  fi
  git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD | gzip -n -9 > "$dest"
  printf '%s\n' "$dest"
}

ipfs_add() {
  local file="$1"
  local answer
  answer=$(curl -fsS -m 180 -X POST --data-binary @"$file" "$IPFS_URL/api/ipfs/add")
  local cid
  cid=$(printf '%s' "$answer" | jq -r '.cid // .Cid // .Hash // empty')
  [ -n "$cid" ] || { say "publish: ipfs add returned no cid: $answer"; exit 1; }
  printf '%s\n' "$cid"
}

# Install one file into the ipfs-public Worker assets/manifest and verify it.
worker_put() {
  local cid="$1" file="$2" label="$3" mime="$4"
  local bytes sha now
  bytes=$(stat -c %s "$file")
  sha=$(sha256sum "$file" | cut -d' ' -f1)
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  install -m 644 "$file" "$CF_ROOT/files/$cid"
  install -m 644 "$file" "$CF/assets/files/$cid"
  python3 - "$CF/assets/manifest.json" "$cid" "$bytes" "$sha" "$mime" <<'PY'
import json, sys
path, cid, size, sha, mime = sys.argv[1:6]
with open(path, encoding="utf-8") as f:
    manifest = json.load(f)
manifest[cid] = {"bytes": int(size), "sha256": sha, "type": mime}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(manifest, f, separators=(",", ":"), sort_keys=True)
import os
os.replace(tmp, path)
PY
  if ! grep -q "^${cid}	" "$CF_ROOT/public.tsv" 2>/dev/null; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$cid" "$bytes" "$sha" "$label" "freebuff2" "0" "$mime" "$now" "" >> "$CF_ROOT/public.tsv"
  fi
}

deploy_worker() {
  local token account wrangler
  token=$(sops -d --extract '["cloudflare"]["api_token"]' "$SOPS_REGISTRY")
  account=$(sops -d --extract '["cloudflare"]["account_id"]' "$SOPS_REGISTRY")
  wrangler=$(command -v wrangler || true)
  [ -n "$wrangler" ] || { say "publish: wrangler not found"; exit 1; }
  ( cd "$CF" && CLOUDFLARE_API_TOKEN="$token" CLOUDFLARE_ACCOUNT_ID="$account" \
      "$wrangler" deploy --config wrangler.toml )
}

verify_public() {
  local cid="$1" file="$2"
  local url="$PUBLIC_BASE/ipfs/$cid"
  local want got
  want=$(sha256sum "$file" | cut -d' ' -f1)
  for _ in 1 2 3 4 5; do
    got=$(curl -fsS -m 30 "$url" 2>/dev/null | sha256sum | cut -d' ' -f1 || true)
    [ "$got" = "$want" ] && { say "  OK   $url"; return 0; }
    sleep 4
  done
  say "publish: $url did not verify (want sha256 $want, got ${got:-none})"
  return 1
}

publish_file() {
  local file="$1" label="$2" mime="$3"
  local cid
  say "  adding $label ($(stat -c %s "$file") bytes) to $IPFS_URL"
  cid=$(ipfs_add "$file")
  say "  cid $cid"
  worker_put "$cid" "$file" "$label" "$mime"
  PUBLISHED_IPFS+=("$cid|$label|$file|$mime")
  printf '%s\n' "$cid"
}

cargo_bin() {
  if [ -n "${CARGO:-}" ] && [ -x "${CARGO:-}" ]; then printf '%s\n' "$CARGO"; return; fi
  if command -v cargo >/dev/null 2>&1; then command -v cargo; return; fi
  ls -d /nix/store/*-cargo-*/bin/cargo 2>/dev/null | grep -v auditable | head -1
}

publish_nora() {
  local index_rel="${NAME:0:2}/${NAME:2:2}/${NAME}"
  if curl -fsS -m 15 "$NORA_URL/cargo/index/$index_rel" 2>/dev/null | grep -q "\"vers\":\"${VERSION}\""; then
    say "  ${NAME} ${VERSION} already indexed in Nora; skipping cargo publish"
  else
    local cargo rustc_dir
    cargo=$(cargo_bin)
    [ -n "$cargo" ] && [ -x "$cargo" ] || { say "publish: no cargo binary"; return 1; }
    rustc_dir=$(dirname "$(ls -d /nix/store/*-rustc-wrapper-*/bin/rustc 2>/dev/null | head -1)")
    (
      export PATH="$(dirname "$cargo"):${rustc_dir}:$PATH"
      cd "$REPO"
      cargo publish --registry nora --allow-dirty --no-verify
    )
  fi
  local crate_url="$NORA_URL/cargo/api/v1/crates/${NAME}/${VERSION}/download"
  local crate_file="$OUT/${NAME}-${VERSION}.crate"
  curl -fsS -m 120 -o "$crate_file" "$crate_url"
  # Run in this shell (not a command substitution) so PUBLISHED_IPFS is kept.
  publish_file "$crate_file" "${NAME}-${VERSION}.crate" "application/octet-stream" >/dev/null
}

STAGES=("$@")
[ ${#STAGES[@]} -gt 0 ] || STAGES=(ipfs nora)

PUBLISHED_IPFS=()
PERFORM_NORA=0
for s in "${STAGES[@]}"; do
  case "$s" in
    ipfs) ;;
    nora) PERFORM_NORA=1 ;;
    *) say "usage: $0 [ipfs] [nora]"; exit 2 ;;
  esac
done

say "== freebuff2 ${VERSION}: archive =="
TARBALL=$(archive_source)
say "  $TARBALL"

if printf '%s\n' "${STAGES[@]}" | grep -qx ipfs; then
  say "== IPFS + ipfs-public Worker =="
  publish_file "$TARBALL" "${NAME}-${VERSION}.tar.gz" "application/x-gzip" >/dev/null
fi

if [ "$PERFORM_NORA" -eq 1 ]; then
  say "== Nora cargo publish =="
  publish_nora >/dev/null
  say "  ${NAME} ${VERSION} is in $NORA_URL"
fi

# Both stages feed the same Worker assets; deploy and verify once at the end.
if [ ${#PUBLISHED_IPFS[@]} -gt 0 ]; then
  say "== ipfs-public Worker deploy =="
  deploy_worker || { say "publish: wrangler deploy failed"; exit 1; }
  for rec in "${PUBLISHED_IPFS[@]}"; do
    IFS='|' read -r cid label file mime <<< "$rec"
    verify_public "$cid" "$file"
  done
fi

python3 - "$OUT/latest.json" "$NAME" "$VERSION" "$PUBLIC_BASE" "$NORA_PUBLIC_URL" "$NORA_PUBLIC_URL" "${PUBLISHED_IPFS[@]}" <<'PY'
import json, os, sys, time
path, name, version, base, nora, _ = sys.argv[1:7]
rows = []
for rec in sys.argv[7:]:
    cid, label, file, mime = rec.split("|", 3)
    rows.append({
        "cid": cid,
        "name": label,
        "bytes": os.path.getsize(file),
        "type": mime,
        "url": f"{base}/ipfs/{cid}",
    })
doc = {
    "name": name,
    "version": version,
    "published_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "github": "https://github.com/jmikedupont2/freebuff2",
    "nora_index": f"sparse+{nora}/cargo/index/",
    "nora": f"{nora}/cargo/api/v1/crates/{name}/{version}/download",
    "files": rows,
}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
print(json.dumps(doc, indent=2))
PY

say "wrote $OUT/latest.json"
