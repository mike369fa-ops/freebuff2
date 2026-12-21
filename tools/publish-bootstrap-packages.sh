#!/usr/bin/env bash
# publish-bootstrap-packages.sh — age-encrypt every bootstrap source and seed
# binary package individually, split oversized ciphertexts to Worker-sized
# chunks, publish all chunks + one package index manifest to kant-ipfs and the
# ipfs-public Worker, and verify a public per-package decrypt roundtrip.
#
#   tools/publish-bootstrap-packages.sh
#
# Env: IPFS_URL (default http://127.0.0.1:8094),
#      IPFS_PUBLIC_ROOT (default /mnt/data3/kant/ipfs-public),
#      IPFS_PUBLIC_BASE (default https://ipfs-public.jmikedupont2.workers.dev),
#      KANT_SOPS_REGISTRY, SOPS_AGE_KEY_FILE, AGE_RECIPIENT,
#      BOOTSTRAP_CHUNK_BYTES (default 20M), PUBLISH_OUT.
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${PUBLISH_OUT:-$REPO/publish/bootstrap-packages}
VERSION=$(python3 - "$REPO/Cargo.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^version\s*=\s*"([^"]+)"', text, re.M)
print(m.group(1) if m else "0.0.0")
PY
)
NAME=freebuff2-bootstrap-packages

IPFS_URL=${IPFS_URL:-http://127.0.0.1:8094}
PUBLIC_BASE=${IPFS_PUBLIC_BASE:-https://ipfs-public.jmikedupont2.workers.dev}
CF_ROOT=${IPFS_PUBLIC_ROOT:-/mnt/data3/kant/ipfs-public}
CF="$CF_ROOT/cf"
SOPS_REGISTRY=${KANT_SOPS_REGISTRY:-/mnt/data1/kant/pastebin/.sops/registry.sops.yaml}
AGE_KEY=${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}
CHUNK_BYTES=${BOOTSTRAP_CHUNK_BYTES:-20M}
export SOPS_AGE_KEY_FILE="$AGE_KEY"

say() { printf '%s\n' "$*" >&2; }
need() { command -v "$1" >/dev/null 2>&1 || { say "publish-bootstrap-packages: missing $1"; exit 1; }; }
for tool in curl jq python3 sha256sum git nix age age-keygen split sops; do need "$tool"; done
need wrangler

mkdir -p "$OUT"

say "== freebuff2 bootstrap packages ${VERSION}: Nix build"
NIX_LOG="$OUT/nix-build.log"
if ! nix build --impure --no-link --print-out-paths \
      -f "$REPO/nix/bootstrap.nix" --argstr version "$VERSION" --argstr mode packages \
      >"$OUT/nix-output.txt" 2>"$NIX_LOG"; then
  tail -40 "$NIX_LOG" >&2
  say "publish-bootstrap-packages: nix build failed"
  exit 1
fi
PKG_OUT=$(tail -1 "$OUT/nix-output.txt")
TSV="$PKG_OUT/packages/PACKAGES.tsv"
[ -f "$TSV" ] || { say "publish-bootstrap-packages: missing $TSV"; exit 1; }
say "  $PKG_OUT"

RECIPIENT=${AGE_RECIPIENT:-$(age-keygen -y "$AGE_KEY" | tr -d '\r\n')}
[ -n "$RECIPIENT" ] || { say "publish-bootstrap-packages: empty age recipient"; exit 1; }
say "  age recipient: $RECIPIENT"

WORK="$OUT/work"
rm -rf "$WORK" "$OUT/verified"
mkdir -p "$WORK" "$OUT/verified"

ipfs_add() {
  local file="$1"
  local answer cid
  answer=$(curl -fsS -m 300 -X POST --data-binary @"$file" "$IPFS_URL/api/ipfs/add")
  cid=$(printf '%s' "$answer" | jq -r '.cid // .Cid // .Hash // empty')
  [ -n "$cid" ] || { say "publish-bootstrap-packages: ipfs add returned no cid: $answer"; exit 1; }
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
      "$cid" "$bytes" "$sha" "$label" "freebuff2-bootstrap-packages" "$idx" "$mime" "$now" "" >> "$CF_ROOT/public.tsv"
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
  local dest="$OUT/verified/$cid"
  local want got
  want=$(sha256sum "$file" | cut -d' ' -f1)
  mkdir -p "$OUT/verified"
  for _ in 1 2 3 4 5 6; do
    if curl -fsS -m 120 -o "$dest" "$url" 2>/dev/null; then
      got=$(sha256sum "$dest" | cut -d' ' -f1)
      [ "$got" = "$want" ] && { say "  OK   $url"; return 0; }
    fi
    sleep 4
  done
  say "publish-bootstrap-packages: $url did not verify (want $want, got ${got:-none})"
  return 1
}

PUBLISHED_IPFS=()
say "== encrypt + publish packages"
declare -a PKG_JSONS=()
pkg_index=0
while IFS=$'\t' read -r kind name file; do
  [ "$kind" = "kind" ] && continue
  [ -n "$file" ] || continue
  plain="$PKG_OUT/packages/$file"
  [ -f "$plain" ] || { say "publish-bootstrap-packages: missing package $plain"; exit 1; }

  pbytes=$(stat -c %s "$plain")
  psha=$(sha256sum "$plain" | cut -d' ' -f1)
  age_file="$WORK/$file.age"
  age -r "$RECIPIENT" -o "$age_file" "$plain"
  abytes=$(stat -c %s "$age_file")
  asha=$(sha256sum "$age_file" | cut -d' ' -f1)

  partdir="$WORK/$file.parts"
  mkdir -p "$partdir"
  prefix="$partdir/$file.age.part-"
  split -b "$CHUNK_BYTES" -d -a 3 "$age_file" "$prefix"
  mapfile -t parts < <(find "$partdir" -maxdepth 1 -type f -name '*.part-*' | sort)
  [ "${#parts[@]}" -gt 0 ] || { say "publish-bootstrap-packages: split produced no chunks for $file"; exit 1; }

  declare -a chunk_recs=()
  idx=0
  for part in "${parts[@]}"; do
    base=$(basename "$part")
    publish_file "$part" "$base" "application/octet-stream" "$idx"
    cbytes=$(stat -c %s "$part")
    csha=$(sha256sum "$part" | cut -d' ' -f1)
    chunk_recs+=("$LAST_CID|$base|$cbytes|$csha|$part")
    idx=$((idx + 1))
  done

  pkg_json="$WORK/package-$(printf '%03d' "$pkg_index").json"
  python3 - "$pkg_json" "$kind" "$name" "$file" "$pbytes" "$psha" \
    "$age_file" "$abytes" "$asha" "$PUBLIC_BASE" "${chunk_recs[@]}" <<'PY'
import json, os, sys
out, kind, name, file, pbytes, psha = sys.argv[1:7]
age_file, abytes, asha, base = sys.argv[7:11]
records = sys.argv[11:]
chunks = []
for rec in records:
    cid, cname, cbytes, csha, _part = rec.split("|", 4)
    chunks.append({
        "index": len(chunks),
        "name": cname,
        "cid": cid,
        "bytes": int(cbytes),
        "sha256": csha,
        "url": f"{base}/ipfs/{cid}",
    })
doc = {
    "kind": kind,
    "name": name,
    "file": file,
    "plaintext": {"name": file, "bytes": int(pbytes), "sha256": psha},
    "ciphertext": {
        "name": f"{file}.age",
        "bytes": int(abytes),
        "sha256": asha,
    },
    "chunks": chunks,
    "reassemble": f"cat chunks in order > {file}.age && age -d -i <age-private-key> {file}.age > {file}",
}
tmp = out + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
os.replace(tmp, out)
PY
  PKG_JSONS+=("$pkg_json")
  pkg_index=$((pkg_index + 1))
  say "  package $file: ${#parts[@]} chunk(s)"
done < "$TSV"

[ "${#PKG_JSONS[@]}" -gt 0 ] || { say "publish-bootstrap-packages: no packages found"; exit 1; }

MANIFEST="$OUT/${NAME}-${VERSION}.manifest.json"
python3 - "$MANIFEST" "$NAME" "$VERSION" "$RECIPIENT" "$CHUNK_BYTES" "$PUBLIC_BASE" "$REPO" "${PKG_JSONS[@]}" <<'PY'
import json, os, sys, time
out, name, version, recipient, chunk_bytes, base, repo = sys.argv[1:8]
packages = [json.load(open(p, encoding="utf-8")) for p in sys.argv[8:]]

full_stack = None
full_path = os.path.join(repo, "publish", "bootstrap-latest.json")
if os.path.exists(full_path):
    with open(full_path, encoding="utf-8") as f:
        full = json.load(f)
    full_stack = {
        "name": full.get("name"),
        "version": full.get("version"),
        "manifest": full.get("manifest"),
        "plaintext": full.get("plaintext"),
        "ciphertext": full.get("ciphertext"),
        "chunk_count": len(full.get("chunks", [])),
        "reassemble": full.get("reassemble"),
    }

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
    "chunk_bytes_setting": chunk_bytes,
    "package_count": len(packages),
    "chunk_count": sum(len(p["chunks"]) for p in packages),
    "packages": packages,
    "full_stack": full_stack,
    "share_hint": "Share one package entry (its chunks + manifest URL) or the full_stack entry with a partner; all payloads are age ciphertext.",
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
deploy_worker || { say "publish-bootstrap-packages: wrangler deploy failed"; exit 1; }

say "== verify public chunks + manifest"
for rec in "${PUBLISHED_IPFS[@]}"; do
  IFS='|' read -r cid label file mime <<< "$rec"
  verify_public "$cid" "$file"
done

say "== roundtrip: per-package public reassemble + age decrypt + plaintext check"
for pkg_json in "${PKG_JSONS[@]}"; do
  file=$(jq -r '.file' "$pkg_json")
  plain="$PKG_OUT/packages/$file"
  want=$(sha256sum "$plain" | cut -d' ' -f1)
  want_age=$(jq -r '.ciphertext.sha256' "$pkg_json")
  rt="$WORK/roundtrip-$file.age"
  : > "$rt"
  while IFS= read -r cid; do
    cat "$OUT/verified/$cid" >> "$rt"
  done < <(jq -r '.chunks[].cid' "$pkg_json")
  got_age=$(sha256sum "$rt" | cut -d' ' -f1)
  [ "$got_age" = "$want_age" ] || { say "publish-bootstrap-packages: ciphertext sha mismatch for $file"; exit 1; }
  got=$(age -d -i "$AGE_KEY" "$rt" | sha256sum | cut -d' ' -f1)
  [ "$got" = "$want" ] || { say "publish-bootstrap-packages: plaintext sha mismatch for $file"; exit 1; }
  rm -f "$rt"
done
say "  roundtrip OK for ${#PKG_JSONS[@]} packages"

python3 - "$REPO/publish/bootstrap-packages-latest.json" "$MANIFEST" \
  "$MANIFEST_CID" "$MANIFEST_BYTES" "$MANIFEST_SHA" "$PUBLIC_BASE" "$PKG_OUT" <<'PY'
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
say "wrote publish/bootstrap-packages-latest.json"
