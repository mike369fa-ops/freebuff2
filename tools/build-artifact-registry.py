#!/usr/bin/env python3
"""Build the freebuff2 artifact registry and stage it into cloudflare/assets.

Artifacts staged here:
  - native Rust gateway/relay/CLI binary (ipfs-public)
  - shared WASM core (ipfs-core.wasm)
  - zos FFI plugin (libzos_ipfs_public.so)
  - browser chat client bundle
  - git source archive and git bundle
  - generated Nix expressions for each artifact + a flake
  - artifacts.json and aggregator.html with per-artifact deterministic chat rooms

Each staged file is addressed by its raw CIDv1 (sha256) and added to
cloudflare/assets/manifest.json. When IPFS_URL is reachable, the same bytes are
also posted to POST /api/ipfs/add and the returned CID is checked against the
computed CID.
"""

from __future__ import annotations

import argparse
import base64
import gzip
import hashlib
import html
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

DEFAULT_PUBLIC_BASE = "https://freebuff2-ipfs-public.purple-fire-b881.workers.dev"

SPECS = [
    {
        "id": "ipfs-public",
        "kind": "native-binary",
        "description": "Native Rust gateway, Kant relay, chat server, and CLI (Linux x86_64).",
        "path": "target/release/ipfs-public",
        "mime": "application/octet-stream",
        "install": "bin",
        "git_paths": [
            "src/bin/ipfs-public.rs",
            "src/berths.rs",
            "crates/ipfs-core/src/lib.rs",
            "Cargo.toml",
            "Cargo.lock",
        ],
    },
    {
        "id": "ipfs-core-wasm",
        "kind": "wasm-core",
        "description": "Shared zero-dependency Kant/chat protocol core compiled to WebAssembly.",
        "path": "assets/ipfs-core.wasm",
        "mime": "application/wasm",
        "install": "wasm",
        "git_paths": [
            "crates/ipfs-core/src/lib.rs",
            "assets/chat.js",
            "assets/chat.html",
            "tools/build-wasm.sh",
        ],
    },
    {
        "id": "zos-ipfs-public",
        "kind": "zos-ffi-plugin",
        "description": "ZOS FFI cdylib plugin exposing the shared Kant protocol core.",
        "path": "crates/zos-ipfs-public/target/release/libzos_ipfs_public.so",
        "mime": "application/octet-stream",
        "install": "plugin",
        "git_paths": [
            "crates/zos-ipfs-public/src/lib.rs",
            "crates/zos-ipfs-public/Cargo.toml",
            "deploy/zos-ipfs-public.manifest.json",
        ],
    },
]


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sri_sha256(data: bytes) -> str:
    return "sha256-" + base64.b64encode(hashlib.sha256(data).digest()).decode("ascii")


def cid_v1_raw(data: bytes) -> str:
    """CIDv1 with the raw codec, sha2-256 multihash, base32 lower-case."""
    digest = hashlib.sha256(data).digest()
    raw = bytes([0x01, 0x55, 0x12, 0x20]) + digest
    return "b" + base64.b32encode(raw).decode("ascii").rstrip("=").lower()


def witness_hex(text: str) -> str:
    """Kant witness: 4 salted FNV-1a rounds, big-endian u64 each."""
    data = text.encode("utf-8")
    out = bytearray()
    for i in range(4):
        h = 0xCBF29CE484222325
        h ^= i
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
        for b in data:
            h ^= b
            h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
        out.extend(h.to_bytes(8, "big"))
    return out.hex()


def nix_str(value: str) -> str:
    return json.dumps(str(value))


def read_cargo_meta(root: Path) -> tuple[str, str]:
    text = (root / "Cargo.toml").read_text(encoding="utf-8")
    version = re.search(r'^version\s*=\s*"([^"]+)"', text, re.M)
    repo = re.search(r'^repository\s*=\s*"([^"]+)"', text, re.M)
    return (
        version.group(1) if version else "0.0.0",
        repo.group(1) if repo else "https://github.com/jmikedupont2/freebuff2",
    )


def git_output(root: Path, *args: str) -> str:
    return subprocess.check_output(["git", *args], cwd=root, text=True).strip()


def make_tar_gz(entries: list[tuple[str, bytes]], prefix: str) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        for name, data in entries:
            info = tarfile.TarInfo(f"{prefix}/{name}")
            info.size = len(data)
            info.mode = 0o644
            info.mtime = 0
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            tf.addfile(info, io.BytesIO(data))
    out = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=out, mtime=0) as gz:
        gz.write(buf.getvalue())
    return out.getvalue()


def make_source_archive(root: Path, out: Path, prefix: str) -> None:
    p1 = subprocess.Popen(
        ["git", "archive", "--format=tar", f"--prefix={prefix}/", "HEAD"],
        cwd=root,
        stdout=subprocess.PIPE,
    )
    with open(out, "wb") as f:
        p2 = subprocess.Popen(["gzip", "-n", "-9"], stdin=p1.stdout, stdout=f)
        assert p1.stdout is not None
        p1.stdout.close()
        p2.communicate()
        if p2.returncode != 0:
            raise SystemExit("git archive | gzip failed")
    if p1.wait() != 0:
        raise SystemExit("git archive failed")


def render_nix_artifact(
    artifact_id: str,
    description: str,
    version: str,
    url: str,
    hash_sri: str,
    install: str,
) -> str:
    lines = [
        f"# Generated by tools/build-artifact-registry.py for {artifact_id}.",
        f"# Build: nix-build {artifact_id}.nix",
        "{ pkgs ? import <nixpkgs> {} }:",
        "pkgs.stdenv.mkDerivation {",
        f"  pname = {nix_str('freebuff2-' + artifact_id)};",
        f"  version = {nix_str(version)};",
        "  src = pkgs.fetchurl {",
        f"    url = {nix_str(url)};",
        f"    hash = {nix_str(hash_sri)};",
        "  };",
    ]
    if install == "source":
        lines += [
            '  phases = [ "unpackPhase" "installPhase" ];',
            "  installPhase = ''",
            "    runHook preInstall",
            '    mkdir -p "$out/share/freebuff2/source"',
            '    cp -a . "$out/share/freebuff2/source/"',
            "    runHook postInstall",
            "  '';",
        ]
    elif install == "chat-client":
        lines += [
            '  phases = [ "unpackPhase" "installPhase" ];',
            "  installPhase = ''",
            "    runHook preInstall",
            '    mkdir -p "$out/share/freebuff2/chat-client"',
            '    cp -a . "$out/share/freebuff2/chat-client/"',
            "    runHook postInstall",
            "  '';",
        ]
    elif install == "git-bundle":
        lines += [
            "  dontUnpack = true;",
            "  installPhase = ''",
            "    runHook preInstall",
            '    install -Dm644 "$src" "$out/share/freebuff2/freebuff2.bundle"',
            "    runHook postInstall",
            "  '';",
        ]
    else:
        target = {
            "bin": ("755", '"$out/bin/ipfs-public"'),
            "wasm": ("644", '"$out/share/freebuff2/ipfs-core.wasm"'),
            "plugin": ("755", '"$out/lib/libzos_ipfs_public.so"'),
        }[install]
        lines += [
            "  dontUnpack = true;",
            "  installPhase = ''",
            "    runHook preInstall",
            f'    install -Dm{target[0]} "$src" {target[1]}',
            "    runHook postInstall",
            "  '';",
        ]
    lines += [
        "  meta = {",
        f"    description = {nix_str(description)};",
        "  };",
        "}",
        "",
    ]
    return "\n".join(lines)


def render_flake(artifact_ids: list[str], version: str, commit: str) -> str:
    lines = [
        "{",
        f'  description = "freebuff2 {version} published binaries and development files ({commit[:12]})";',
        '  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";',
        "  outputs = { self, nixpkgs }:",
        "    let",
        '      systems = [ "x86_64-linux" ];',
        "      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});",
        "    in {",
        "      packages = forAllSystems (system: pkgs: {",
    ]
    for artifact_id in artifact_ids:
        lines.append(f"        {artifact_id} = import ./{artifact_id}.nix {{ inherit pkgs; }};")
    lines += [
        "        default = import ./ipfs-public.nix { inherit pkgs; };",
        "      });",
        "      apps = forAllSystems (system: pkgs: {",
        '        ipfs-public = { type = "app"; program = "${self.packages.${system}.ipfs-public}/bin/ipfs-public"; };',
        "        default = self.apps.${system}.ipfs-public;",
        "      });",
        "      devShells = forAllSystems (system: pkgs: {",
        "        default = pkgs.mkShell {",
        "          packages = [",
        "            (import ./ipfs-public.nix { inherit pkgs; })",
        "            (import ./freebuff2-source.nix { inherit pkgs; })",
        "          ];",
        "        };",
        "      });",
        "    };",
        "}",
        "",
    ]
    return "\n".join(lines)


def render_aggregator(registry: dict, base: str) -> str:
    esc = lambda value: html.escape(str(value), quote=True)
    generated = esc(registry["generated_at"])
    git = registry["git"]
    chat = registry["chat"]["aggregator"]
    parts = [
        "<!doctype html>",
        '<html lang="en">',
        "<head>",
        '<meta charset="utf-8">',
        '<meta name="viewport" content="width=device-width, initial-scale=1">',
        "<title>freebuff2 artifact aggregator</title>",
        "<style>",
        "  :root { color-scheme: dark; }",
        '  body { font: 15px/1.5 system-ui, -apple-system, "Segoe UI", sans-serif; max-width: 1100px; margin: 2rem auto; padding: 0 1rem 3rem; background: #0b0f0c; color: #d6ead6; }',
        "  h1 { font-size: 1.6rem; margin-bottom: .2rem; }",
        "  h2 { font-size: 1.15rem; margin: 0 0 .5rem; }",
        "  a { color: #7fdcff; }",
        "  code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; color: #c8ffd0; word-break: break-all; }",
        "  .muted { color: #8aa08a; font-size: 13px; }",
        "  .card { border: 1px solid #22382a; background: #111812; padding: 14px 16px; border-radius: 10px; margin: 1rem 0; }",
        "  .artifact { border: 1px solid #22382a; background: #0d130e; border-radius: 10px; padding: 12px 14px; margin: 10px 0; }",
        "  .artifact h3 { margin: 0 0 4px; font-size: 1.05rem; }",
        "  .links { display: flex; flex-wrap: wrap; gap: 8px 14px; margin: 8px 0; }",
        "  .meta { display: grid; grid-template-columns: max-content 1fr; gap: 2px 10px; font-size: 13px; }",
        "  .meta div:nth-child(odd) { color: #8aa08a; }",
        "  pre { background: #060906; border: 1px solid #1c3525; border-radius: 6px; padding: 10px; overflow: auto; white-space: pre-wrap; }",
        "</style>",
        "</head>",
        "<body>",
        "<h1>freebuff2 artifact aggregator</h1>",
        f'<p class="muted">Generated {generated} · version {esc(registry["version"])} · commit <a href="{esc(git["commit_url"])}"><code>{esc(git["commit"][:12])}</code></a> · <a href="/artifacts.json">artifacts.json</a></p>',
        '<section class="card">',
        "<h2>Central chat room</h2>",
        f'<p>Aggregator room ID: <code>{esc(chat["room"])}</code></p>',
        f'<p><a href="{esc(chat["url"])}">Open the central aggregator chat room</a></p>',
        f'<p class="muted">Every binary/artifact has its own room below; all rooms use the same-origin relay <code>/relay</code>.</p>',
        "</section>",
        '<section class="card">',
        "<h2>Git and source</h2>",
        f'<p>Repository: <a href="{esc(git["repo_url"])}">{esc(git["repo_url"])}</a></p>',
        f'<p>Commit: <a href="{esc(git["commit_url"])}"><code>{esc(git["commit"])}</code></a></p>',
    ]
    if git.get("archive"):
        a = git["archive"]
        parts.append(
            f'<p>Source archive: <a href="{esc(a["ipfs"]["url"])}">ipfs://{esc(a["cid"])}</a> · <code>{esc(a["name"])}</code></p>'
        )
    if git.get("bundle"):
        b = git["bundle"]
        parts.append(
            f'<p>Git bundle (<code>{esc(b["name"])}</code>): <a href="{esc(b["ipfs"]["url"])}">download</a> · CID <code>{esc(b["cid"])}</code></p>'
        )
    parts += [
        f'<pre>git clone {esc(git["repo_url"])}\n# offline from the bundle:\ngit clone freebuff2-{esc(registry["version"])}.bundle</pre>',
        "</section>",
        '<section class="card">',
        "<h2>Nix files</h2>",
        '<p class="muted">Each derivation is standalone and fetches the exact published bytes by CID and SHA-256.</p>',
        '<div class="links">',
        f'<a href="{esc(registry["nix"]["flake"]["url"])}">flake.nix</a>',
        f'<a href="{esc(registry["nix"]["flake"]["ipfs_url"])}">flake.nix (IPFS)</a>',
    ]
    for nf in registry["nix"]["files"]:
        parts.append(f'<a href="{esc(nf["url"])}">{esc(nf["name"])}</a>')
    parts.append("</div>")
    first_nix = next((nf for nf in registry["nix"]["files"] if nf["name"] == "ipfs-public.nix"), None)
    if first_nix:
        cmd = (
            "nix-build -E 'import (builtins.fetchurl { "
            f'url = "{first_nix["url"]}"; hash = "{first_nix["hash"]}";'
            " }) {}'"
        )
        parts.append(f"<pre>{esc(cmd)}</pre>")
    parts += [
        "</section>",
        '<section class="card">',
        "<h2>Binaries and files</h2>",
        '<p class="muted">Each item has IPFS download, Nix derivation, Git source links, and its own chat room.</p>',
    ]
    for art in registry["artifacts"]:
        parts += [
            '<article class="artifact">',
            f'<h3>{esc(art["id"])} <span class="muted">· {esc(art["kind"])} · {art["bytes"]} bytes</span></h3>',
            f'<p>{esc(art["description"])}</p>',
            '<div class="links">',
            f'<a href="{esc(art["ipfs"]["url"])}">IPFS download</a>',
            f'<a href="{esc(art["nix"]["url"])}">Nix file</a>',
            f'<a href="{esc(art["nix"]["ipfs_url"])}">Nix file (IPFS)</a>',
            f'<a href="{esc(art["chat"]["url"])}">Chat room</a>',
        ]
        for git_file in art["git"].get("files", []):
            parts.append(
                f'<a href="{esc(git_file["blob_url"])}">git:{esc(git_file["path"])}</a>'
            )
        if not art["git"].get("files"):
            parts.append(f'<a href="{esc(art["git"]["commit_url"])}">Git commit</a>')
        parts += [
            "</div>",
            '<div class="meta">',
            "<div>IPFS CID</div>",
            f'<div><code>{esc(art["cid"])}</code></div>',
            "<div>SHA-256</div>",
            f'<div><code>{esc(art["sha256"])}</code></div>',
            "<div>Nix hash</div>",
            f'<div><code>{esc(art["nix"]["hash"])}</code></div>',
            "<div>Chat room</div>",
            f'<div><code>{esc(art["chat"]["room"])}</code> · <a href="{esc(art["chat"]["url"])}">open</a></div>',
            "<div>Git source</div>",
            f'<div>{esc(", ".join(art["git"].get("paths", [])) or "repository commit")}</div>',
            "</div>",
            "</article>",
        ]
    parts += [
        "</section>",
        f'<p class="muted">Gateway: <a href="{esc(base)}/artifacts.json">{esc(base)}/artifacts.json</a> · central room <code>{esc(chat["room"])}</code></p>',
        "</body>",
        "</html>",
        "",
    ]
    return "\n".join(parts)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=Path(__file__).resolve().parent.parent)
    ap.add_argument("--assets", default=None, help="cloudflare/assets directory")
    ap.add_argument("--public-base", default=os.environ.get("PUBLIC_BASE", DEFAULT_PUBLIC_BASE))
    args = ap.parse_args()

    root = Path(args.root).resolve()
    assets = Path(args.assets).resolve() if args.assets else root / "cloudflare" / "assets"
    base = args.public_base.rstrip("/")
    files_dir = assets / "files"
    nix_dir = assets / "nix"
    files_dir.mkdir(parents=True, exist_ok=True)
    if nix_dir.exists():
        shutil.rmtree(nix_dir)
    nix_dir.mkdir(parents=True, exist_ok=True)
    for entry in files_dir.iterdir():
        if entry.name == ".gitkeep":
            continue
        if entry.is_dir():
            shutil.rmtree(entry)
        else:
            entry.unlink()

    version, repo_url = read_cargo_meta(root)
    commit = git_output(root, "rev-parse", "HEAD")
    commit_url = f"{repo_url}/commit/{commit}"
    manifest: dict[str, dict] = {}

    ipfs_url = os.environ.get("IPFS_URL", "").strip()
    ipfs_state = {"active": bool(ipfs_url), "checked": False}

    def maybe_ipfs_add(data: bytes, cid: str) -> None:
        if not ipfs_state["active"]:
            return
        req = urllib.request.Request(
            ipfs_url.rstrip("/") + "/api/ipfs/add", data=data, method="POST"
        )
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                obj = json.load(resp)
        except Exception as exc:  # local IPFS is optional (e.g. CI has no daemon)
            if not ipfs_state["checked"]:
                print(f"artifact-registry: local IPFS add skipped ({exc})", file=sys.stderr)
                ipfs_state["active"] = False
            return
        ipfs_state["checked"] = True
        got = obj.get("cid") or obj.get("Cid") or obj.get("Hash")
        if got != cid:
            raise SystemExit(f"artifact-registry: IPFS CID mismatch for {cid}: got {got!r}")

    def stage(data: bytes, mime: str) -> tuple[str, str, int]:
        cid = cid_v1_raw(data)
        sha = sha256_hex(data)
        (files_dir / cid).write_bytes(data)
        manifest[cid] = {"bytes": len(data), "sha256": sha, "type": mime}
        maybe_ipfs_add(data, cid)
        return cid, sha, len(data)

    def git_record(git_paths: list[str]) -> dict:
        files = []
        for rel in git_paths:
            p = root / rel
            if not p.exists():
                continue
            kind_path = "tree" if p.is_dir() else "blob"
            files.append(
                {
                    "path": rel,
                    "blob_url": f"{repo_url}/{kind_path}/{commit}/{rel}",
                    "raw_url": f"{repo_url}/raw/{commit}/{rel}",
                }
            )
        return {
            "repo_url": repo_url,
            "commit": commit,
            "commit_url": commit_url,
            "paths": [f["path"] for f in files],
            "files": files,
        }

    with tempfile.TemporaryDirectory(prefix="freebuff2-artifacts-") as td:
        tmp = Path(td)
        source_archive_path = tmp / f"freebuff2-{version}.tar.gz"
        make_source_archive(root, source_archive_path, f"freebuff2-{version}")
        bundle_path = tmp / f"freebuff2-{version}-{commit[:12]}.bundle"
        proc = subprocess.run(
            ["git", "bundle", "create", str(bundle_path), "HEAD"],
            cwd=root,
            text=True,
            capture_output=True,
        )
        if proc.returncode != 0:
            raise SystemExit(f"git bundle create failed: {proc.stderr.strip()}")
        chat_entries = []
        for rel in ["assets/chat.html", "assets/chat.js", "assets/ipfs-core.wasm", "assets/door-client.js"]:
            p = root / rel
            if p.exists():
                chat_entries.append((rel, p.read_bytes()))
        chat_client_path = tmp / f"freebuff2-chat-client-{version}.tar.gz"
        chat_client_path.write_bytes(make_tar_gz(chat_entries, "freebuff2-chat-client"))

        generated_specs = [
            {
                "id": "freebuff2-chat-client",
                "kind": "browser-chat-client",
                "description": "Browser chat client bundle (chat.html, chat.js, ipfs-core.wasm, door-client.js).",
                "path": str(chat_client_path),
                "logical_path": f"freebuff2-chat-client-{version}.tar.gz",
                "mime": "application/x-gzip",
                "install": "chat-client",
                "git_paths": [
                    "assets/chat.html",
                    "assets/chat.js",
                    "assets/ipfs-core.wasm",
                    "assets/door-client.js",
                ],
            },
            {
                "id": "freebuff2-source",
                "kind": "git-archive",
                "description": f"Git archive of freebuff2 {version} at commit {commit[:12]} for development.",
                "path": str(source_archive_path),
                "logical_path": f"freebuff2-{version}.tar.gz",
                "mime": "application/x-gzip",
                "install": "source",
                "git_paths": [
                    "README.md",
                    "Cargo.toml",
                    "Cargo.lock",
                    "src/",
                    "crates/",
                    "assets/",
                    "cloudflare/",
                    "deploy/",
                    "docs/",
                    "nix/",
                    "tools/",
                ],
            },
            {
                "id": "freebuff2-git-bundle",
                "kind": "git-bundle",
                "description": f"Complete git bundle of freebuff2 at commit {commit[:12]} (clone offline).",
                "path": str(bundle_path),
                "logical_path": f"freebuff2-{version}-{commit[:12]}.bundle",
                "mime": "application/octet-stream",
                "install": "git-bundle",
                "git_paths": [],
            },
        ]

        artifacts = []
        nix_records = []
        for spec in SPECS + generated_specs:
            p = Path(spec["path"])
            if not p.is_absolute():
                p = root / p
            if not p.exists():
                raise SystemExit(
                    f"artifact-registry: missing {spec['path']} (build it before staging)"
                )
            data = p.read_bytes()
            cid, sha, size = stage(data, spec["mime"])
            nix_name = f"{spec['id']}.nix"
            nix_text = render_nix_artifact(
                spec["id"],
                spec["description"],
                version,
                f"{base}/ipfs/{cid}",
                sri_sha256(data),
                spec["install"],
            )
            nix_bytes = nix_text.encode("utf-8")
            nix_cid, nix_sha, _ = stage(nix_bytes, "text/plain; charset=utf-8")
            (nix_dir / nix_name).write_text(nix_text, encoding="utf-8")
            nix_record = {
                "name": nix_name,
                "path": f"/nix/{nix_name}",
                "url": f"{base}/nix/{nix_name}",
                "ipfs_cid": nix_cid,
                "ipfs_url": f"{base}/ipfs/{nix_cid}",
                "sha256": nix_sha,
                "hash": sri_sha256(nix_bytes),
            }
            nix_records.append(nix_record)
            room_secret = f"freebuff2:artifact:{spec['id']}"
            room = witness_hex(room_secret)
            artifacts.append(
                {
                    "id": spec["id"],
                    "name": spec["id"],
                    "kind": spec["kind"],
                    "description": spec["description"],
                    "file": spec.get("logical_path", spec.get("path", spec["id"])),
                    "mime": spec["mime"],
                    "bytes": size,
                    "sha256": sha,
                    "cid": cid,
                    "ipfs": {"cid": cid, "url": f"{base}/ipfs/{cid}"},
                    "nix": nix_record,
                    "git": git_record(spec["git_paths"]),
                    "chat": {
                        "name": f"freebuff2 {spec['id']}",
                        "secret": room_secret,
                        "room": room,
                        "url": f"{base}/chat?room={room}",
                    },
                }
            )

        artifact_ids = [a["id"] for a in artifacts]
        flake_text = render_flake(artifact_ids, version, commit)
        flake_bytes = flake_text.encode("utf-8")
        flake_cid, flake_sha, _ = stage(flake_bytes, "text/plain; charset=utf-8")
        (nix_dir / "flake.nix").write_text(flake_text, encoding="utf-8")
        flake_record = {
            "name": "flake.nix",
            "path": "/nix/flake.nix",
            "url": f"{base}/nix/flake.nix",
            "ipfs_cid": flake_cid,
            "ipfs_url": f"{base}/ipfs/{flake_cid}",
            "sha256": flake_sha,
            "hash": sri_sha256(flake_bytes),
        }
        nix_records.append(flake_record)

        by_id = {a["id"]: a for a in artifacts}
        central_secret = "freebuff2:aggregator"
        central_room = witness_hex(central_secret)
        registry = {
            "service": "freebuff2 artifact registry",
            "version": version,
            "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "public_base": base,
            "git": {
                "repo_url": repo_url,
                "commit": commit,
                "commit_url": commit_url,
                "archive": by_id.get("freebuff2-source"),
                "bundle": by_id.get("freebuff2-git-bundle"),
            },
            "nix": {
                "flake": flake_record,
                "files": nix_records,
            },
            "chat": {
                "default_relay": "/relay",
                "aggregator": {
                    "name": "freebuff2 central aggregator",
                    "secret": central_secret,
                    "room": central_room,
                    "url": f"{base}/chat?room={central_room}",
                },
            },
            "aggregator": {
                "page": "/aggregator",
                "url": f"{base}/aggregator",
                "json": "/artifacts.json",
                "json_url": f"{base}/artifacts.json",
            },
            "artifacts": artifacts,
        }

        aggregator_html = render_aggregator(registry, base)
        (assets / "aggregator.html").write_text(aggregator_html, encoding="utf-8")
        stage(aggregator_html.encode("utf-8"), "text/html; charset=utf-8")

        registry_json = json.dumps(registry, indent=2) + "\n"
        (assets / "artifacts.json").write_text(registry_json, encoding="utf-8")
        stage(registry_json.encode("utf-8"), "application/json")

    manifest_path = assets / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, separators=(",", ":"), sort_keys=True) + "\n", encoding="utf-8")
    summary = {
        "artifacts": len(artifacts),
        "manifest_cids": len(manifest),
        "aggregator": f"{base}/aggregator",
        "artifacts_json": f"{base}/artifacts.json",
        "central_room": central_room,
        "local_ipfs_added": ipfs_state["checked"],
        "artifact_cids": {a["id"]: a["cid"] for a in artifacts},
    }
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
