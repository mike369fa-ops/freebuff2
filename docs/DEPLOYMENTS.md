# Deployments — IPFS, Cloudflare, Nora

Measured on this host on 2026-12-21. Every row names the live unit, port, URL
or file that was checked; commands are the ones that produced the answers.

## IPFS

| Piece | Where | State (2026-12-21) |
|---|---|---|
| `kant-ipfs.service` | `/usr/local/bin/kant-ipfs run --repo /mnt/data3/kant/ipfs-server/repo --key /mnt/data3/kant/ipfs-server/identity.key --api 127.0.0.1:8094 --tcp /ip4/0.0.0.0/tcp/4002 --quic /ip4/0.0.0.0/udp/4002/quic-v1` | **active**; our own IPFS server (bitswap + Kademlia DHT + HTTP gateway, no kubo). Peers via relay `127.0.0.1:4101` and `74.15.54.226:4001`; external `https` multiaddr through the `ipfs-public` Worker. |
| `kant-ipfs` add API | `POST http://127.0.0.1:8094/api/ipfs/add` with raw bytes → `{"cid": "..."}` | Used by `golive-export` / `golive-reify` and `tools/publish-public.sh`. |
| `gust-fast-ipfs.service` (kubo) | `deploy/units/fast-ipfs.service`: kubo 0.43.1, repo `/mnt/data1/ipfs`, API `127.0.0.1:5001`, gateway `127.0.0.1:8118`, swarm `0.0.0.0:4501` | **inactive since 2026-12-14**. `fast-ipfs publish` (the Nora crate-store → IPFS stage) needs it up. `/mnt/data1` is 100% full (6.4 G free). |
| `kant-p2p` relay | `/usr/local/bin/kant-p2p node --listen /ip4/0.0.0.0/tcp/4201 --store /mnt/data3/kant/ipfs` | **active** (libp2p relay for browsers/Workers). |
| `zos-ipfs-gateway`, `zos-ipfs-public`, `zos-ipfs-chroot-repo` | `zos_server ipfs-gateway` instances | **active**; local Rust IPFS gateways (repo, public publish area, chroot store). |
| Public IPFS gateway (Worker assets) | `https://ipfs-public.jmikedupont2.workers.dev/ipfs/<cid>` | **200**; serves 1,466 CIDs from the Worker asset manifest. Root `/` lists them as JSON. `/health` is 404 (expected — route is `/ipfs/<cid>`). |
| Nginx IPFS fronts (documented in `fast/docs/ipfs-service.md`) | `/ipfs/` → pastebin block handler `:8090`; `/ipfs-gw/` → `:8118`; `/ipfs-rpc/` → `:5001` | Fronts defined in `/etc/nginx-sm-merged/services.d/pastebin.conf`; `https://solana.solfunmeme.com/ipfs-gw/<cid>` timed out on 2026-12-21 because the kubo upstream on `:8118` is down. |

The Nora crate store is mirrored to IPFS by `fast/deploy/bin/fast-ipfs publish`
(`ipfs add -r --pin --cid-version 1` over
`/mnt/data3/ci-root/srv/data1/nora/storage/cargo`), recorded at
`/home/mdupont/projects/fast/runs/fast-chain/ipfs-publish.json`. First publish
2026-11-28: `bafybeieygawmzw4xvnbg4emy3wjlhbczh6vrrl6vpk7atyypw3lfqtpmfe`
(5,556 files, 13,495 blocks). Repeat publishes dedupe.

## Cloudflare

| Piece | Where | State (2026-12-21) |
|---|---|---|
| `ipfs-public` Worker | `/mnt/data3/kant/ipfs-public/cf` — `wrangler.toml`, `worker.js`, `relay.js`, `store.js`; account id `0ceffbadd0a04623896f5317a1e40d94` | **live** at `https://ipfs-public.jmikedupont2.workers.dev`. Routes: `/ipfs/<cid>` (asset bytes, trustless raw via `format=raw` / `Accept: application/vnd.ipld.raw`), `/` and `/api/list` (published CID list), `/loader` (browser loader), `/relay/` (Kant rooms, Durable Object `Room`, migration tag `v1`). |
| Worker assets | `/mnt/data3/kant/ipfs-public/cf/assets/` (`manifest.json`, `files/<cid>`) and mirror `/mnt/data3/kant/ipfs-public/files/<cid>`, index `/mnt/data3/kant/ipfs-public/public.tsv` | 1,466 CIDs at the first audit on 2026-12-21; publishing this repo's archive and crate appends entries (check `jq length /mnt/data3/kant/ipfs-public/cf/assets/manifest.json` for the live count). New files need both `files/` copies + manifest row + `public.tsv` row + `wrangler deploy`. |
| Credentials | SOPS registry `/mnt/data1/kant/pastebin/.sops/registry.sops.yaml`, keys `["cloudflare"]["api_token"]` and `["cloudflare"]["account_id"]`; age key `~/.config/sops/age/keys.txt` | Both extract cleanly with `sops -d --extract`. `wrangler whoami` reports **not logged in** — deploys use `CLOUDFLARE_API_TOKEN` + `CLOUDFLARE_ACCOUNT_ID` from SOPS, not an interactive login. |
| Cloudflare Pages publish drain | `fast/deploy/units/cloudflare-publish.path` + `cloudflare-publish-drain.service`, script `fast/deploy/bin/cloudflare-publish` | Watches `/mnt/data3/kant/publish-queue/*.json`, uploads built static sites with the SOPS token as `mdupont`. |
| Other Workers | `kant-relay-v1.purple-fire-b881.workers.dev` (kant-zk-relay), `twitterstorm-control-node.jmikedupont2.workers.dev`, `fabric.solfunmeme.com/board/health` via `infra/` terrars stack | Documented in `/mnt/data3/projects_real/system-manager/docs/PAIRED_SERVICES.md` and `infra/src/main.rs`; not touched by this repo's publish script. |
| System-manager deploy stack | `/mnt/data3/projects_real/system-manager/infra/` → `stacks/cloudflare.tf.json`; pipeline `fabric-cloudflare` in `pipelight.toml` | Describes Worker/KV resources; wrangler owns the Durable Object board script. |

## Nora

| Piece | Where | State (2026-12-21) |
|---|---|---|
| `nora-host.service` | `RootDirectory=/mnt/data3/ci-root`, `/nix/store/4wqs1j51r1cknasqvq49fg8ddhz3pa7g-nora-0.9.2/bin/nora serve`, `127.0.0.1:4000` | **active**. Storage `/srv/data1/nora/storage` (host: `/mnt/data3/ci-root/srv/data1/nora/storage`), config `/srv/data1/nora/config/nora.toml`, `NORA_PUBLIC_URL=https://solana.solfunmeme.com/nora/`. |
| Health / metrics | `http://127.0.0.1:4000/health`, `/metrics` | `{"status":"healthy","version":"0.9.2","storage":{...,"total_size_bytes":1084939473},"registries":{"cargo":"ok","pypi":"ok","npm":"ok","raw":"ok"}}`; public `/nora/health` returns **200** through nginx. |
| Cargo sparse index | `http://127.0.0.1:4000/cargo/index/` (local) → `https://solana.solfunmeme.com/nora/cargo/index/` (public) | `/cargo/index/config.json` advertises `api` and `dl` under `https://solana.solfunmeme.com/nora/cargo`; public config returns **200**. |
| Cargo client config | `~/.cargo/config.toml`: `[registries.nora] index = "sparse+http://127.0.0.1:4000/cargo/index/"`; `[source.crates-io] replace-with = "nora-mirror"` | Token present in `~/.cargo/credentials.toml` (`registry.nora` / `registries.nora`); valid for `cargo publish --registry nora`. |
| Crate store | `/mnt/data3/ci-root/srv/data1/nora/storage/cargo/<name>/<version>/<name>-<version>.crate` | Served by Nora and publishable to IPFS with `fast-ipfs publish`. |

## Publishing this repo

`tools/publish-public.sh` does the three public steps in one run:

1. `git archive HEAD` → deterministic `publish/freebuff2-<version>.tar.gz`.
2. `POST http://127.0.0.1:8094/api/ipfs/add` with the tarball bytes → CID;
   installs the bytes into `/mnt/data3/kant/ipfs-public/{files,cf/assets/files}/<cid>`,
   updates `cf/assets/manifest.json` and `public.tsv`, and runs
   `wrangler deploy --config wrangler.toml` with SOPS credentials.
3. `cargo publish --registry nora --no-verify` for the crate manifest, then
   downloads the `.crate` from Nora and publishes that to IPFS/Worker too.

It records CIDs, sizes, sha256 and URLs in `publish/latest.json` (tracked in git
but excluded from the source tarball via `.gitattributes`, so the archive
does not depend on its own publish record). `NORA_URL` selects the local Nora
API used for publish checks (default `http://127.0.0.1:4000`), while
`NORA_PUBLIC_URL` (default `https://solana.solfunmeme.com/nora`) is what gets
recorded as the public download URL.
