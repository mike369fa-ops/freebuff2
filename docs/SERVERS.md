# Servers — current inventory and adding more

The public stack is deliberately small and each piece can be duplicated on a
new host without changing the publish flow: the source is addressed by CID in
IPFS, the crate by name/version in Nora, and the gateway by a Cloudflare Worker
that only needs the asset manifest.

## Current inventory (measured 2026-12-21)

| Host / role | Runs | Public surface | State |
|---|---|---|---|
| This host (`solana.solfunmeme.com`) — content + registry | `kant-ipfs` (`:8094`, swarm `:4002`), `kant-p2p` (`:4201`), `nora-host` (`:4000`), `zos_server ipfs-gateway` ×3, nginx (`:80/:443`) | `https://solana.solfunmeme.com/nora/` (Nora), `https://solana.solfunmeme.com/ipfs-gw/` (kubo front, currently down), relay `/relay` | IPFS + Nora active; kubo `fast-ipfs` inactive and `/mnt/data1` is 100% full |
| Cloudflare edge (`ipfs-public`) | Worker + Durable Object `Room` + static assets, account `0ceffbadd0a04623896f5317a1e40d94` | `https://ipfs-public.jmikedupont2.workers.dev` — `/ipfs/<cid>`, `/loader`, `/relay/`, `/` | active, 1,466 CIDs in asset manifest |
| Cloudflare edge (other) | `kant-relay-v1` worker (`kant-zk-relay`), `twitterstorm-control-node` worker | `https://kant-relay-v1.purple-fire-b881.workers.dev`, `https://twitterstorm-control-node.jmikedupont2.workers.dev` | documented in `system-manager/docs/PAIRED_SERVICES.md` |
| Peer relay | `74.15.54.226:4001` (libp2p) | circuit relay for `kant-ipfs` | referenced in `kant-ipfs` args |

## What "more servers" buys

| Bottleneck today | Second server fixes it |
|---|---|
| `/mnt/data1` at 100% (6.4 G free): `fast-ipfs` cannot run, the IPFS/gateway front times out | New host with disk runs kubo or `kant-ipfs` and pins the published CIDs; add its multiaddr to `IPFS_GATEWAYS` / swarm peers |
| One Nora host (`127.0.0.1:4000`) serves all cargo builds | Second Nora host serving a copy of the crate store; point `source.nora-mirror` at it or put both behind a proxy |
| One Cloudflare account/Worker serves all `/ipfs/<cid>` traffic | A second `ipfs-public` Worker on another account/zone (same assets manifest) or a self-hosted gateway on the new host |
| Public access depends on `solana.solfunmeme.com` DNS + nginx | New host with its own A/AAAA record or Cloudflare Tunnel |

## Add a server: checklist

1. **Provision the host** with enough disk for the pins (the Nora cargo tree
   alone is ~657 MB / 13.5k blocks; `/mnt/data1` headroom is the warning).
2. **IPFS replica**: run `kant-ipfs` (or kubo) with its own repo and identity;
   join the existing swarm via `--relay` / `--external` multiaddrs; then pull
   the published trees and pin them, e.g. `fast-ipfs pull <cid> --dest <dir>`
   (re-hashes with `ipfs add -r --only-hash` and refuses a mismatch).
3. **Nora replica**: copy or pull
   `srv/data1/nora/storage/cargo` into the new host's storage path, install the
   same `nora.toml` (`[server] host = "127.0.0.1"`, `port = 4000`,
   `[cargo] proxy = "https://crates.io"`), run `nora serve`, and verify
   `/health` plus `/cargo/index/config.json`. Keep `NORA_PUBLIC_URL` pointing
   at the host's public name.
4. **Cloudflare replica**: copy `/mnt/data3/kant/ipfs-public/cf` to the new
   deployment, change `name` in `wrangler.toml` (and `account_id` if it is a
   different account), deploy with `CLOUDFLARE_API_TOKEN` /
   `CLOUDFLARE_ACCOUNT_ID` from the SOPS registry, and verify a known CID
   returns 200 with matching sha256. The friend-facing deploy bundle and
   instructions are in `docs/DEPLOY_IPFS_GATEWAY_CF.md`.
5. **Register the front**: add the new endpoint to the `IPFS_GATEWAYS` list
   used by the pastebin resolver, to any nginx upstream, and to
   `system-manager`'s `ports/ports.json` if it binds a berth (portd owns the
   durable port registry; `mdns` blocks advertise LAN fronts).
6. **Record it**: add the host, role, endpoint and date to the inventory table
   above and commit.

## Ports and ownership (do not invent new ones)

| Port | Owner |
|---|---|
| `4000` | Nora registry (berth `nora`, loopback) |
| `5001` / `8118` / `4501` | kubo `fast-ipfs` API / gateway / swarm (registered in `ports/ports.json`) |
| `8094` | `kant-ipfs` API on this host |
| `4201` | `kant-p2p` libp2p relay |
| `4001` | Nora's second instance / reserved — do not bind kubo's default swarm port here |
| `8870` | `tile-service` (tile pages, mounts) |

New hosts should register their ports in `/mnt/data3/projects_real/system-manager/ports/ports.json`
and follow the `system-manager` `all-services` flake instead of hand-editing
units.
