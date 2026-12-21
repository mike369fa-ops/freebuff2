# Deploying the `ipfs-public` IPFS gateway on Cloudflare

This guide deploys the `ipfs-public` Cloudflare Worker on a friend's own
Cloudflare account. The same Worker code runs the live instance at
<https://ipfs-public.jmikedupont2.workers.dev>.

**Deploy bundle:** https://ipfs-public.pages.dev/ipfs-public-cf-2026-12-21.tar.gz

**Static guide mirror:** https://ipfs-public.pages.dev/

**Rust/WASM port:** the same gateway/relay/chat protocol is implemented as a shared zero-dependency Rust core (`crates/ipfs-core`) compiled natively (server, CLI, zos plugin) and to `wasm32-unknown-unknown` (`assets/ipfs-core.wasm`, used by the browser chat client). See §9 below.

## What you are deploying

`ipfs-public` is a Cloudflare Worker with Workers Static Assets. It provides:

| Route | What it does |
|---|---|
| `GET /ipfs/<cid>` | Serves a published file by CID. Supports `?format=raw` or `Accept: application/vnd.ipld.raw` for trustless raw block responses. |
| `GET /` and `GET /api/list` | Returns `{service, count, cids}` for the published manifest. |
| `GET /loader` | Browser room/file loader UI (`assets/loader.html` + `loader.js`). |
| `/relay/*` | Optional Kant room relay backed by a SQLite Durable Object (`Room`). |

Important: this is a **manifest-backed static IPFS gateway**, not a full IPFS
DHT node. It only serves CIDs listed in `assets/manifest.json` whose bytes are
present in `assets/files/<cid>`. Other CIDs return 404 until you add and redeploy
them.

## What you need

- A Cloudflare account with Workers enabled.
- Node.js and npm (or `npx`) and Wrangler 4.x:
  ```bash
  npm install -g wrangler
  wrangler --version
  ```
- Your own Cloudflare login or a scoped API token with Workers edit access.
- If you keep `/relay/`, your Cloudflare plan must allow Durable Objects.
- You do **not** need the source host's SOPS/age keys, Cloudflare account ID,
  token, `.wrangler/` state, or existing 1.5 GB asset mirror.

## 1. Get and extract the deploy bundle

Download the bundle from the URL at the top of this guide, then:

```bash
tar -xzf ipfs-public-cf-2026-12-21.tar.gz
cd ipfs-public-cf
```

The bundle contains:

```text
wrangler.toml
worker.js
relay.js
store.js
assets/loader.html
assets/loader.js
assets/loader-sw.js
assets/manifest.json   # starts as {}
assets/files/
README.md
```

It deliberately excludes the live deployment's `.wrangler/` directory,
credentials, backups, and published asset files.

## 2. Configure `wrangler.toml`

The bundle ships with:

```toml
name = "ipfs-public"
main = "worker.js"
compatibility_date = "2026-01-01"
workers_dev = true

# Set account_id only if Wrangler cannot pick your account automatically:
# account_id = "<your-cloudflare-account-id>"

# One Durable Object per Kant room, served under /relay/.
[[durable_objects.bindings]]
name = "ROOMS"
class_name = "Room"

[[migrations]]
tag = "v1"
new_sqlite_classes = ["Room"]

[assets]
directory = "./assets"
binding = "ASSETS"
```

Change `name` if you want a different Worker name. Leave `account_id` commented
out unless your login has access to multiple accounts; in that case set it to
your own account ID.

If you want a custom domain instead of only `workers.dev`, add the route in the
Cloudflare dashboard or in `wrangler.toml`. Keep `workers_dev = true` while
testing.

### Loader base URL

`assets/loader.js` contains:

```js
const CF_BASE = "https://ipfs-public.jmikedupont2.workers.dev";
```

Change that to your Worker URL (for example
`https://ipfs-public.<your-subdomain>.workers.dev`) if you use `/loader`.

## 3. Authenticate Wrangler

```bash
# Interactive browser login:
wrangler login
```

Or use an API token from the Cloudflare dashboard:

```bash
export CLOUDFLARE_API_TOKEN="<token with Edit Cloudflare Workers>"
export CLOUDFLARE_ACCOUNT_ID="<your account id>"
```

Do not put the token in `wrangler.toml`, the bundle, or git.

## 4. Deploy

From the extracted `ipfs-public-cf` directory:

```bash
wrangler deploy --config wrangler.toml
```

Wrangler uploads the Worker, the `assets/` directory, and the Durable Object
migration, then prints the public URL, for example:

```text
https://ipfs-public.<your-subdomain>.workers.dev
```

## 5. Verify the deployment

```bash
WORKER="https://ipfs-public.<your-subdomain>.workers.dev"

curl -fsS "$WORKER/" | jq .
curl -fsS "$WORKER/relay/health" | jq .
```

With the fresh bundle and empty manifest, `/` should look like:

```json
{"service":"zos ipfs public","count":0,"cids":[]}
```

`/relay/health` should return an `ok: true` JSON response. `/health` on the root
path is not a route (404 is expected); use `/relay/health` for the relay.

If `curl` returns HTTP 429 from a `*.workers.dev` hostname, Cloudflare's edge is
temporarily rate-limiting your client IP; the deploy itself may have succeeded.
Retry later or use a custom domain.

## 6. Publish and serve your own CID

The Worker does not fetch from the IPFS network. To serve a file:

1. Add the file to an IPFS node to compute its CID. With our local
   `kant-ipfs` API:

   ```bash
   curl -fsS -X POST --data-binary @myfile \
     http://127.0.0.1:8094/api/ipfs/add
   # {"cid":"bafkrei..."}
   ```

   Or with a local kubo node:

   ```bash
   CID=$(ipfs add -q --raw-leaves --cid-version 1 myfile)
   ```

2. Copy the bytes into the Worker assets and update the manifest:

   ```bash
   CID="bafkrei..."   # from step 1
   install -m 644 myfile "assets/files/$CID"

   python3 - "$CID" myfile application/octet-stream <<'PY'
   import hashlib, json, os, sys
   cid, path, mime = sys.argv[1:4]
   data = open(path, "rb").read()
   manifest_path = "assets/manifest.json"
   manifest = json.load(open(manifest_path, encoding="utf-8"))
   manifest[cid] = {
       "bytes": len(data),
       "sha256": hashlib.sha256(data).hexdigest(),
       "type": mime,
   }
   with open(manifest_path + ".tmp", "w", encoding="utf-8") as f:
       json.dump(manifest, f, separators=(",", ":"), sort_keys=True)
   os.replace(manifest_path + ".tmp", manifest_path)
   PY
   ```

   Use the real content type for `mime` (for example `application/json` or
   `text/markdown`).

3. Redeploy:

   ```bash
   wrangler deploy --config wrangler.toml
   ```

4. Verify the bytes and SHA-256:

   ```bash
   curl -fsS "$WORKER/ipfs/$CID" -o /tmp/downloaded.bin
   sha256sum myfile /tmp/downloaded.bin

   # Optional raw-block check:
   curl -fsS -H 'Accept: application/vnd.ipld.raw' \
     "$WORKER/ipfs/$CID" | cmp - myfile
   ```

### Optional: mirror the existing published files

The live deployment currently serves about 1,535 CIDs from roughly 1.5 GB of
assets. To mirror that content on your own Worker, copy
`assets/manifest.json` and `assets/files/` from
`/mnt/data3/kant/ipfs-public/cf/assets` (or pull the list from the live `/`
endpoint and copy each `/ipfs/<cid>`), then deploy. Check your Cloudflare plan's
static-asset limits before uploading the full mirror.

## 7. Optional: remove the relay

If you only need the IPFS gateway and do not want rooms:

- In `worker.js`, remove the `handleRelay`/`Room` import, `export { Room };`,
  and the `/relay` routing branch.
- In `wrangler.toml`, remove the `[[durable_objects.bindings]]` and
  `[[migrations]]` blocks.

Then redeploy. If you keep the relay, keep those blocks and make sure your
account/plan supports Durable Objects.

## 8. Updating and troubleshooting

| Symptom | Cause / fix |
|---|---|
| `404 {"error":"cid is not published here"}` | CID is not in `assets/manifest.json`, or you have not redeployed after adding it. |
| `500 {"error":"published but file missing in assets"}` | Manifest has the CID, but `assets/files/<cid>` is missing from the deployed assets. |
| `405 method not allowed` | Only GET/HEAD/OPTIONS are allowed on the IPFS routes (POST is allowed on `/relay/room/...`). |
| HTTP 429 on `*.workers.dev` | Cloudflare edge rate limit on that hostname/client; retry later or use a custom domain. |
| `/loader` calls the old host | Change `CF_BASE` in `assets/loader.js` to your Worker URL and redeploy. |
| Deploy fails around Durable Objects | Your plan/account does not permit Durable Objects, or the migration tag conflicts. Remove the relay and DO blocks if you do not need rooms. |

To redeploy after any change:

```bash
wrangler deploy --config wrangler.toml
```

Useful commands:

```bash
wrangler tail                    # live Worker logs
wrangler deployments list        # deployment history
```

## 9. Rust/WASM port: gateway, relay, chat client, CLI, zos plugin, tile server

The repository now contains a shared zero-dependency Rust core that is compiled
for native use and for WebAssembly, then reused by every surface:

| Surface | Artifact / entrypoint | Uses core for |
|---|---|---|
| Browser chat client | `assets/chat.html`, `assets/chat.js`, `/chat` | invite parsing, room derivation, `kzchat` encode/parse + witness checks via `/ipfs-core.wasm` |
| Native server | `ipfs-public serve` / `ipfs-public relay` (`src/bin/ipfs-public.rs`) | relay witness/pass/sender logic, serves `/ipfs-core.wasm`, `/chat`, `/tile/ipfs-public` |
| Native CLI | `ipfs-public witness\|room\|encode\|parse\|invite` | all protocol operations directly |
| zos CLI/FFI plugin | `crates/zos-ipfs-public` (`libzos_ipfs_public.so`) | operations `status`, `about`, `witness`, `room`, `encode`, `parse`, `invite`, `tile` |
| Tile server | `deploy/ipfs-public-tile.mount.json` + `/tile/ipfs-public` | JSON/HTTP tile actions backed by the same core |

### 9.1 Build the WASM core and native binary

**Rust/WASM source bundle:** https://ipfs-public.pages.dev/freebuff2-ipfs-public-rs-2026-12-21.tar.gz  
**Public chat client (static HTML/WASM, enter any relay URL):** https://ipfs-public.pages.dev/chat.html

```bash
cd freebuff2
tools/build-wasm.sh                      # cargo build wasm32-unknown-unknown + install assets/ipfs-core.wasm
cargo build --release --bin ipfs-public # native server + CLI
cargo build --manifest-path crates/zos-ipfs-public/Cargo.toml --release
```

If `cargo`/`lld` are not on PATH, `tools/build-wasm.sh` searches `/nix/store`
for a cargo and `wasm-ld`/`lld` and uses them. WASM exports:
`core_health`, `core_witness`, `core_derive_room`, `core_encode_chat`,
`core_parse_room_line`, `core_parse_invite`, plus `core_alloc`/`core_free`
(the result buffer is `[u64 little-endian total_len][utf-8 payload]`).

### 9.2 Run the gateway + relay + chat client

```bash
./target/release/ipfs-public serve \
  --bind 127.0.0.1:8788 \
  --assets-dir /path/to/ipfs-public/assets \
  --state-dir ./relay-state
```

- `http://127.0.0.1:8788/` and `/api/list`: manifest-backed gateway list.
- `/ipfs/<cid>`: published file bytes (same routes as the Cloudflare Worker).
- `/relay/health`, `/relay/room/<room>` (GET/POST), `/relay/stats/<room>`: Kant relay.
- `/chat`: browser chat UI. It loads `/ipfs-core.wasm`; the same origin relay default is `/relay`.
- `/tile/ipfs-public`: tile-server endpoint (see §9.5).

### 9.3 Run the standalone relay and deploy it

The standalone relay speaks the same protocol as the Cloudflare `/relay/*`
Worker and the Node `kant-relay` (HTTP polling and long-poll are implemented;
WebSocket `/ws` returns 426 — use `GET /room/<room>?cursor=N&wait=S`).

```bash
./target/release/ipfs-public relay \
  --bind 0.0.0.0:8787 \
  --state-dir /var/lib/freebuff2-relay
# add --memory for a non-persistent test relay
```

Endpoints: `GET /health`, `GET /room/<room>?cursor=N&wait=S`,
`POST /room/<room>` (newline-separated lines; `x-kant-invite` / `x-kant-pass`
validated), `GET /stats/<room>`, `GET /chat`, `GET /chat.js`,
`GET /ipfs-core.wasm`, `GET|POST /tile/ipfs-public`.

**systemd deploy on a VPS:**

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin freebuff2
sudo mkdir -p /opt/freebuff2/bin
sudo install -m 755 target/release/ipfs-public /opt/freebuff2/bin/ipfs-public
sudo install -m 644 deploy/freebuff2-relay.service /etc/systemd/system/freebuff2-relay.service
sudo systemctl daemon-reload
sudo systemctl enable --now freebuff2-relay
curl -fsS http://127.0.0.1:8787/health | jq .
```

The unit listens on `127.0.0.1:8787`, persists rooms under
`/var/lib/freebuff2-relay`, and runs as user `freebuff2`. Put TLS in front of
it (Caddy example):

```caddyfile
relay.example.com {
    reverse_proxy 127.0.0.1:8787
}
```

or use nginx `proxy_pass http://127.0.0.1:8787;`. For a quick public test
tunnel: `cloudflared tunnel --url http://127.0.0.1:8787`. Open
`https://relay.example.com/chat`, or use `/relay/health` as the relay URL base
in the chat form (the form expects the relay's API base, e.g.
`https://relay.example.com` for this Rust relay, or
`https://<your-worker>.workers.dev/relay` for the JS Worker).

### 9.4 Chat client and CLI

Open `/chat` on the Rust server (or the static copy at
<https://ipfs-public.pages.dev/chat.html>; or host `assets/chat.html`,
`assets/chat.js`, and `assets/ipfs-core.wasm` together), enter the relay base
URL, then either paste
a `kzinvite` invite link/code or enter a 64-hex room id / shared secret. The
client derives the room as `witness(secret)`, verifies every `kzchat`/`kzat`
line against its witness in WASM, polls `/room/<room>?cursor=N&wait=20`, and
POSTs with `x-kant-invite` when an invite is present. It works against both the
Rust relay and the existing Cloudflare Worker relay.

Native/CLI examples (same core):

```bash
./target/release/ipfs-public witness "hello"
./target/release/ipfs-public room 0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20
ROOM=$(./target/release/ipfs-public room 0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20)
LINE=$(./target/release/ipfs-public encode "$ROOM" alice 1 "hello room")
./target/release/ipfs-public parse "$LINE" "$ROOM"
```

### 9.5 zos plugin and tile server

**zos FFI plugin:** build `libzos_ipfs_public.so` and install it with
`deploy/zos-ipfs-public.manifest.json`; the plugin exports the standard
`zos_plugin_name/version/description/init/destroy/free_string/invoke` ABI and
operations `status`, `about`, `witness`, `room`, `encode`, `parse`, `invite`,
`tile`. Example input JSON for `encode`:
`{"room":"...","sender":"alice","seq":1,"text":"hello"}`.

**Tile server:** copy `deploy/ipfs-public-tile.mount.json` into the tile
server's mounts directory (for the pastebin/fast tile servers this is a
`*.mount.json` / `*.json` in the configured mounts dir) and reload the tile
server. The mount is a `kant-tile/1` HTTP provider pointing at
`http://127.0.0.1:8788/tile/ipfs-public`, so run `ipfs-public serve` on 8788.
Tile calls:

```bash
curl -fsS http://127.0.0.1:8788/tile/ipfs-public | jq .
curl -fsS -X POST http://127.0.0.1:8788/tile/ipfs-public \
  -H 'content-type: application/json' \
  -d '{"action":"witness","text":"hello"}' | jq .
curl -fsS -X POST http://127.0.0.1:8788/tile/ipfs-public \
  -H 'content-type: application/json' \
  -d '{"action":"encode","room":"<64-hex-room>","sender":"alice","seq":1,"text":"hello"}' | jq .
```

Actions: `status`, `witness`, `room`, `encode`, `parse`, `invite`. The tile is
served by the Rust server; the mounted tile server only proxies the HTTP
provider.

## 10. Deploy to Cloudflare from GitHub Actions

`.github/workflows/cloudflare.yml` makes deployment easy for another user:
on every push to `main` (or manual **Run workflow**) it builds the shared
Rust/WASM core, builds the native `ipfs-public` relay/server/CLI, builds the
`zos-ipfs-public` plugin, runs the Rust tests, uploads the artifacts, stages
`cloudflare/assets/`, and deploys the Cloudflare Worker gateway + Durable Object
relay + WASM chat UI from `cloudflare/`.

**For a user's own Cloudflare account:**

1. Fork or clone <https://github.com/jmikedupont2/freebuff2> on GitHub.
2. Create a Cloudflare API token: **My Profile → API Tokens → Create Token →
   Edit Cloudflare Workers** template (Workers Scripts: Edit for your account).
   Copy the token and your Cloudflare account ID.
3. In the GitHub repository: **Settings → Secrets and variables → Actions →
   New repository secret** and add:
   - `CLOUDFLARE_API_TOKEN` — the token from step 2
   - `CLOUDFLARE_ACCOUNT_ID` — your account ID
4. Optional: under **Settings → Secrets and variables → Actions → Variables**,
   add `CLOUDFLARE_WORKER_NAME` (defaults to `ipfs-public`). Set it to a fresh
   name such as `freebuff2-ipfs-public` if you already have an `ipfs-public`
   Worker you want to keep.
   **Do not overwrite an existing `ipfs-public` Worker unless you intend to
   replace its manifest:** this template's `cloudflare/assets/manifest.json`
   starts as `{}` and contains no published files.
5. Push to `main`, or open **Actions → Build Rust/WASM and deploy Cloudflare
   Worker → Run workflow**.
6. If the two secrets are not set, the workflow still builds/tests and uploads
   the Rust/WASM artifacts; the Cloudflare deploy step is automatically skipped.
7. After deploy, open:
   - `https://<worker-name>.<your-subdomain>.workers.dev/` — gateway manifest
   - `https://<worker-name>.<your-subdomain>.workers.dev/relay/health` — relay
   - `https://<worker-name>.<your-subdomain>.workers.dev/chat` — WASM chat UI
     (defaults to same-origin `/relay`; enter a room invite or room id)
   - `https://<worker-name>.<your-subdomain>.workers.dev/loader` — original
     loader UI

The Worker name comes from the `CLOUDFLARE_WORKER_NAME` repository variable
(default `ipfs-public`) and is applied to `cloudflare/wrangler.toml` during the
workflow; locally you can edit `name` in `cloudflare/wrangler.toml` directly.
The Worker uses Durable Objects (`Room`, SQLite-backed); your
account/plan must allow Durable Objects if you keep `/relay/`. To keep only the
gateway, remove the `[[durable_objects.bindings]]` / `[[migrations]]` blocks and
the relay route from `worker.js`.

**Local equivalent:**

```bash
tools/build-wasm.sh
tools/stage-cloudflare.sh
cd cloudflare
npx wrangler@4.168.0 deploy --config wrangler.toml
```

A native Rust TCP relay cannot run directly on Cloudflare Workers; the Worker
deployment uses the Worker/DO relay in `cloudflare/` together with the same
Rust/WASM protocol core and browser chat client. For the standalone Rust relay
on a VPS, use §9.3.

## Security notes

- Do not ship `.wrangler/`, API tokens, SOPS keys, or `account_id` from another
  account in your deployment bundle.
- The manifest is an allow-list: publishing a file means adding its bytes and
  manifest entry, then redeploying.
- The Worker serves CORS-open GET/HEAD bytes for published CIDs; keep private
  material encrypted before it reaches the Worker if it should not be public.
- The Rust relay is rate-limited for passless posts and validates pass headers;
  put it behind TLS and a firewall/reverse proxy, and keep `--state-dir` on a
  persistent volume.
