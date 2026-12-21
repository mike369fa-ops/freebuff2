# freebuff2

← [projects index (all projects, newest → oldest)](file:///home/mdupont/projects/INDEX.md) · auto-generated 2026-12-09 07:50

---

# freebuff2

A loose collection of source fragments extracted from the Kant pastebin ecosystem — no manifest, no README, just three standalone files. Together they cover process isolation (assigning each spawned chrooted process a unique address/port), sandbox bootstrapping (an overlayfs "Theseus root" that reuses the host filesystem read-only with a writable upper layer), and the browser side of the pastebin's "door" rendering feature (WASM-powered frame drawing in the page).

- **Stack:** Rust (single module, no `Cargo.toml`), Bash, browser JavaScript (WebAssembly ABI client).
- **Structure:**
  - `src/berths.rs` — 355-line module: zone/port registry (`127.64.<zone>.1`, `fd00:64:<zone>::1`), persisted in `/mnt/data3/kant-pastebin/berths.json`, hands `BERTH_ADDR`/`BERTH_URL` to children
  - `tools/theseus-root.sh` — overlayfs chroot manager over `/` + `/mnt/data*` mounts with `status|mount|umount|sweep` commands; upper layer is the only state
  - `assets/door-client.js` — 148-line browser client for `/door/api` + `door.wasm` (`door_alloc`/`door_render` ABI), mirrors `scripts/door-wasm.mjs`
- **Entry points:** none formal; each file is self-documenting via a header comment.
- **Git:** not a git repo.
- **Status:** files dated Nov 20 – Dec 3 2026; scratch/fragment stage — `berths.rs` notes it is temporary until `portd`/`harbourmaster` take over, and there is no build configuration.


Linked from [`freebuff2`](/home/mdupont/projects/freebuff2)


## Subdirectories (3) — newest first

| Directory | Modified | Contents | Note |
|---|---|---|---|
| [tools](tools/INDEX.md) | 2026-12-02 17:45 | 0 dirs, 1 files |  |
| [src](src/INDEX.md) | 2026-11-20 16:44 | 0 dirs, 1 files |  |
| [assets](assets/INDEX.md) | 2026-11-20 15:43 | 0 dirs, 1 files |  |

---
3 directories, 0 files indexed.
