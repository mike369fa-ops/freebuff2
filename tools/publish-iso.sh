#!/usr/bin/env bash
# publish-iso.sh — build the Nix bootable distribution ISO, verify its
# contents + El Torito boot record, age-encrypt and split it, publish the
# encrypted ISO chunks + manifest to kant-ipfs and the ipfs-public Worker,
# and verify a public decrypt roundtrip against the local ISO.
#
#   tools/publish-iso.sh
#
# Env: IPFS_URL (default http://127.0.0.1:8094),
#      IPFS_PUBLIC_ROOT (default /mnt/data3/kant/ipfs-public),
#      IPFS_PUBLIC_BASE (default https://ipfs-public.jmikedupont2.workers.dev),
#      KANT_SOPS_REGISTRY, SOPS_AGE_KEY_FILE, AGE_RECIPIENT,
#      BOOTSTRAP_CHUNK_BYTES (default 20M), PUBLISH_OUT.
set -euo pipefail

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${PUBLISH_OUT:-$REPO/publish/iso}
VERSION=$(python3 - "$REPO/Cargo.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^version\s*=\s*"([^"]+)"', text, re.M)
print(m.group(1) if m else "0.0.0")
PY
)
NAME=freebuff2-distribution
ISO_NAME="${NAME}-${VERSION}.iso"

IPFS_URL=${IPFS_URL:-http://127.0.0.1:8094}
PUBLIC_BASE=${IPFS_PUBLIC_BASE:-https://ipfs-public.jmikedupont2.workers.dev}
CF_ROOT=${IPFS_PUBLIC_ROOT:-/mnt/data3/kant/ipfs-public}
CF="$CF_ROOT/cf"
SOPS_REGISTRY=${KANT_SOPS_REGISTRY:-/mnt/data1/kant/pastebin/.sops/registry.sops.yaml}
AGE_KEY=${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}
CHUNK_BYTES=${BOOTSTRAP_CHUNK_BYTES:-20M}
export SOPS_AGE_KEY_FILE="$AGE_KEY"

say() { printf '%s\n' "$*" >&2; }
need() { command -v "$1" >/dev/null 2>&1 || { say "publish-iso: missing $1"; exit 1; }; }
for tool in curl jq python3 sha256sum git nix age age-keygen split sops; do need "$tool"; done
need wrangler

mkdir -p "$OUT"

say "== freebuff2 distribution ISO ${VERSION}: Nix build"
NIX_LOG="$OUT/nix-build.log"
if ! nix build --impure --no-link --print-out-paths \
      -f "$REPO/nix/bootstrap.nix" --argstr version "$VERSION" --argstr mode iso \
      >"$OUT/nix-output.txt" 2>"$NIX_LOG"; then
  tail -50 "$NIX_LOG" >&2
  say "publish-iso: nix build failed"
  exit 1
fi
NIX_ISO=$(tail -1 "$OUT/nix-output.txt")
[ -f "$NIX_ISO" ] || { say "publish-iso: nix output is not a file: $NIX_ISO"; exit 1; }
ISO="$OUT/$ISO_NAME"
install -m 644 "$NIX_ISO" "$ISO"
ISO_BYTES=$(stat -c %s "$ISO")
ISO_SHA=$(sha256sum "$ISO" | cut -d' ' -f1)
say "  $ISO ($ISO_BYTES bytes)"
say "  sha256 $ISO_SHA"

say "== verify ISO filesystem + El Torito boot record"
XORRISO=$(nix eval --raw nixpkgs#xorriso.outPath 2>/dev/null)/bin/xorriso
[ -x "$XORRISO" ] || { say "publish-iso: xorriso not found at $XORRISO"; exit 1; }
"$XORRISO" -indev "$ISO" -find / -maxdepth 3 -type f > "$OUT/iso-contents.txt"
for want in README-DISK.txt boot/vmlinuz boot/initrd.img boot/isolinux/isolinux.bin boot/isolinux/ldlinux.c32; do
  grep -q "$want" "$OUT/iso-contents.txt" || { say "publish-iso: missing $want in ISO"; cat "$OUT/iso-contents.txt" >&2; exit 1; }
done
grep -q '/develop/docs/ISO.md' "$OUT/iso-contents.txt" \
  || { say "publish-iso: /develop tree missing from ISO"; exit 1; }
"$XORRISO" -indev "$ISO" -report_el_torito plain > "$OUT/el-torito.txt"
grep -qi 'El Torito' "$OUT/el-torito.txt" || { say "publish-iso: no El Torito boot record"; exit 1; }
ok_files=$(wc -l < "$OUT/iso-contents.txt")
say "  ISO files: $ok_files; El Torito boot record present"

RECIPIENT=${AGE_RECIPIENT:-$(age-keygen -y "$AGE_KEY" | tr -d '\r\n')}
[ -n "$RECIPIENT" ] || { say "publish-iso: empty age recipient"; exit 1; }
say "== age encryption"
AGE_NAME="${ISO_NAME}.age"
AGE_FILE="$OUT/$AGE_NAME"
rm -f "$AGE_FILE"
age -r "$RECIPIENT" -o "$AGE_FILE" "$ISO"
AGE_BYTES=$(stat -c %s "$AGE_FILE")
AGE_SHA=$(sha256sum "$AGE_FILE" | cut -d' ' -f1)
say "  recipient $RECIPIENT"
say "  $AGE_NAME ($AGE_BYTES bytes, sha256 $AGE_SHA)"

WORK="$OUT/work"
rm -rf "$WORK" "$OUT/verified"
mkdir -p "$WORK" "$OUT/verified"
CHUNK_DIR="$WORK/chunks"
mkdir -p "$CHUNK_DIR"
CHUNK_PREFIX="$CHUNK_DIR/${NAME}-${VERSION}.iso.age.part-"
split -b "$CHUNK_BYTES" -d -a 3 "$AGE_FILE" "$CHUNK_PREFIX"
mapfile -t CHUNK_FILES < <(find "$CHUNK_DIR" -maxdepth 1 -type f -name '*.part-*' | sort)
[ "${#CHUNK_FILES[@]}" -gt 0 ] || { say "publish-iso: split produced no chunks"; exit 1; }
say "== ${#CHUNK_FILES[@]} encrypted ISO chunks (split -b $CHUNK_BYTES)"

ipfs_add() {
  local file="$1"
  local answer cid
  answer=$(curl -fsS -m 300 -X POST --data-binary @"$file" "$IPFS_URL/api/ipfs/add")
  cid=$(printf '%s' "$answer" | jq -r '.cid // .Cid // .Hash // empty')
  [ -n "$cid" ] || { say "publish-iso: ipfs add returned no cid: $answer"; exit 1; }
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
      "$cid" "$bytes" "$sha" "$label" "freebuff2-distribution" "$idx" "$mime" "$now" "" >> "$CF_ROOT/public.tsv"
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
    if curl -fsS -m 180 -o "$dest" "$url" 2>/dev/null; then
      got=$(sha256sum "$dest" | cut -d' ' -f1)
      [ "$got" = "$want" ] && { say "  OK   $url"; return 0; }
    fi
    sleep 4
  done
  say "publish-iso: $url did not verify (want $want, got ${got:-none})"
  return 1
}

PUBLISHED_IPFS=()
say "== IPFS + ipfs-public Worker (encrypted ISO chunks)"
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
  "$ISO_NAME" "$ISO_BYTES" "$ISO_SHA" \
  "$AGE_NAME" "$AGE_BYTES" "$AGE_SHA" \
  "$CHUNK_BYTES" "$PUBLIC_BASE" "$REPO" "${CHUNK_RECORDS[@]}" <<'PY'
import json, os, sys, time
out, name, version, recipient, iso_name, iso_bytes, iso_sha = sys.argv[1:8]
age_name, age_bytes, age_sha, chunk_bytes, base, repo = sys.argv[8:14]
records = sys.argv[14:]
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

def load(name):
    path = os.path.join(repo, "publish", name)
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        return json.load(f)

full = load("bootstrap-latest.json")
packages = load("bootstrap-packages-latest.json")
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
    "iso": {"name": iso_name, "bytes": int(iso_bytes), "sha256": iso_sha},
    "ciphertext": {"name": age_name, "bytes": int(age_bytes), "sha256": age_sha},
    "chunk_bytes_setting": chunk_bytes,
    "chunks": chunks,
    "reassemble": "cat chunks in order > freebuff2-distribution.iso.age && age -d -i <keys.txt> freebuff2-distribution.iso.age > freebuff2-distribution.iso",
    "boot": "BIOS/El Torito via syslinux isolinux; kernel pkgs.linuxPackages.kernel (6.18.68); gzip cpio initramfs = bootstrap rootfs + /develop + /init",
    "about": "Bootable live distribution disk. The initramfs root is the Nix-built bootstrap rootfs with /src sources, TinyCC/GNU make seed, and /develop tooling.",
    "develop_tree": ["README.md", "Cargo.toml", "docs/", "tools/", "src/", "assets/", "nix/", "publish/bootstrap-latest.json", "publish/bootstrap-packages-latest.json"],
    "full_stack": None if full is None else {
        "manifest": full.get("manifest"),
        "chunks": len(full.get("chunks", [])),
        "plaintext": full.get("plaintext"),
    },
    "packages": None if packages is None else {
        "manifest": packages.get("manifest"),
        "package_count": packages.get("package_count"),
        "chunk_count": packages.get("chunk_count"),
    },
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
deploy_worker || { say "publish-iso: wrangler deploy failed"; exit 1; }

say "== verify public chunks + manifest"
for rec in "${PUBLISHED_IPFS[@]}"; do
  IFS='|' read -r cid label file mime <<< "$rec"
  verify_public "$cid" "$file"
done

say "== roundtrip: reassemble public ISO chunks, age decrypt, compare local ISO"
RT="$WORK/roundtrip.iso.age"
: > "$RT"
for rec in "${CHUNK_RECORDS[@]}"; do
  IFS='|' read -r cid cname cbytes csha _file <<< "$rec"
  cat "$OUT/verified/$cid" >> "$RT"
done
GOT_AGE_SHA=$(sha256sum "$RT" | cut -d' ' -f1)
[ "$GOT_AGE_SHA" = "$AGE_SHA" ] || { say "publish-iso: reassembled ciphertext sha mismatch"; exit 1; }
GOT_ISO_SHA=$(age -d -i "$AGE_KEY" "$RT" | sha256sum | cut -d' ' -f1)
[ "$GOT_ISO_SHA" = "$ISO_SHA" ] || { say "publish-iso: decrypted ISO sha mismatch"; exit 1; }
rm -f "$RT"
say "  roundtrip OK (decrypted ISO SHA matches $ISO_SHA)"

python3 - "$REPO/publish/iso-latest.json" "$MANIFEST" \
  "$MANIFEST_CID" "$MANIFEST_BYTES" "$MANIFEST_SHA" "$PUBLIC_BASE" "$NIX_ISO" <<'PY'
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
say "wrote publish/iso-latest.json"
