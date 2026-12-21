// Browser chat client for a Kant relay, using the shared Rust core compiled to
// WebAssembly (`/ipfs-core.wasm`).  All invite parsing, room derivation, chat
// line encoding/parsing and witness verification happen inside the WASM core;
// this file only handles DOM, fetch polling, and WASM memory marshalling.
(function () {
  "use strict";

  const textEncoder = new TextEncoder();
  const textDecoder = new TextDecoder();
  const core = { exports: null, promise: null };
  const DEFAULT_RELAY = (typeof window !== "undefined" && typeof window.CHAT_DEFAULT_RELAY === "string"
    ? window.CHAT_DEFAULT_RELAY
    : "").replace(/\/+$/, "");
  const CORE_WASM_URL = (typeof window !== "undefined" && window.CHAT_CORE_WASM) || "/ipfs-core.wasm";

  function normalizeRelay(value) {
    return String(value || "").trim().replace(/\/+$/, "");
  }

  async function ensureCore() {
    if (core.exports) return core.exports;
    if (!core.promise) {
      core.promise = (async () => {
        const res = await fetch(CORE_WASM_URL);
        if (!res.ok) throw new Error(`cannot load ${CORE_WASM_URL} (HTTP ${res.status})`);
        const { instance } = await WebAssembly.instantiate(await res.arrayBuffer(), {});
        core.exports = instance.exports;
        return core.exports;
      })();
    }
    return core.promise;
  }

  function alloc(ex, bytes) {
    const len = Math.max(bytes.length, 1);
    const ptr = Number(ex.core_alloc(len));
    new Uint8Array(ex.memory.buffer, ptr, bytes.length).set(bytes);
    return [ptr, len, bytes.length];
  }

  function freeInput(ex, ptr, allocLen) {
    ex.core_free(ptr, allocLen);
  }

  function readResult(ex, ptr) {
    if (!ptr) return "";
    const total = Number(new DataView(ex.memory.buffer).getBigUint64(ptr, true));
    const payloadLen = Math.max(total - 8, 0);
    const text = textDecoder.decode(new Uint8Array(ex.memory.buffer, ptr + 8, payloadLen));
    ex.core_free(ptr, total);
    return text;
  }

  async function coreWitness(bytes) {
    const ex = await ensureCore();
    const [p, allocLen] = alloc(ex, bytes);
    const out = readResult(ex, ex.core_witness(p, bytes.length));
    freeInput(ex, p, allocLen);
    return out;
  }

  async function coreDeriveRoom(secretHex) {
    const ex = await ensureCore();
    const bytes = textEncoder.encode(String(secretHex));
    const [p, allocLen] = alloc(ex, bytes);
    const out = readResult(ex, ex.core_derive_room(p, bytes.length));
    freeInput(ex, p, allocLen);
    return out;
  }

  async function coreEncodeChat(room, sender, seq, text) {
    const ex = await ensureCore();
    const roomBytes = textEncoder.encode(String(room));
    const senderBytes = textEncoder.encode(String(sender));
    const bodyBytes = textEncoder.encode(String(text));
    const [rp, rAlloc] = alloc(ex, roomBytes);
    const [sp, sAlloc] = alloc(ex, senderBytes);
    const [bp, bAlloc] = alloc(ex, bodyBytes);
    const out = readResult(
      ex,
      ex.core_encode_chat(rp, roomBytes.length, sp, senderBytes.length, BigInt(seq), bp, bodyBytes.length)
    );
    freeInput(ex, rp, rAlloc);
    freeInput(ex, sp, sAlloc);
    freeInput(ex, bp, bAlloc);
    return out;
  }

  async function coreParseInvite(text) {
    const ex = await ensureCore();
    const bytes = textEncoder.encode(String(text));
    const [p, allocLen] = alloc(ex, bytes);
    const out = readResult(ex, ex.core_parse_invite(p, bytes.length));
    freeInput(ex, p, allocLen);
    if (!out) return null;
    try { return JSON.parse(out); } catch { return null; }
  }

  async function coreParseRoomLine(line, room) {
    const ex = await ensureCore();
    const lineBytes = textEncoder.encode(String(line));
    const roomBytes = textEncoder.encode(String(room || ""));
    const [lp, lAlloc] = alloc(ex, lineBytes);
    const [rp, rAlloc] = alloc(ex, roomBytes);
    const out = readResult(
      ex,
      ex.core_parse_room_line(lp, lineBytes.length, rp, roomBytes.length)
    );
    freeInput(ex, lp, lAlloc);
    freeInput(ex, rp, rAlloc);
    if (!out) return null;
    try { return JSON.parse(out); } catch { return null; }
  }

  async function parseRoomLines(lines, room) {
    const out = [];
    const seen = new Set();
    for (const line of lines || []) {
      if (seen.has(line)) continue;
      seen.add(line);
      const msg = await coreParseRoomLine(line, room);
      if (msg) out.push(msg);
    }
    out.sort((a, b) => (BigInt(a.seq) < BigInt(b.seq) ? -1 : BigInt(a.seq) > BigInt(b.seq) ? 1 : 0));
    return out;
  }

  // Node tests can load the pure WASM helpers without a DOM.
  if (typeof module !== "undefined" && module.exports) {
    module.exports = {
      ensureCore, coreWitness, coreDeriveRoom, coreEncodeChat, coreParseInvite,
      coreParseRoomLine, parseRoomLines,
    };
  }
  if (typeof document === "undefined") return;

  const $ = (id) => document.getElementById(id);
  const state = {
    invite: null,
    room: "",
    relay: "",
    sender: "",
    cursor: 0,
    rawLines: [],
    messages: [],
    seen: new Set(),
    session: 0,
    pollTimer: null,
    pollFailures: 0,
    pollError: false,
    connected: false,
  };

  function setStatus(text, cls = "") {
    const el = $("status");
    el.className = cls || "muted";
    el.textContent = text;
  }

  function setEnabled(on) {
    $("say").disabled = !on;
    $("send").disabled = !on;
  }

  function addRawLines(lines) {
    let added = false;
    for (const raw of lines || []) {
      const line = String(raw).trim();
      if (!line || state.seen.has(line)) continue;
      state.seen.add(line);
      state.rawLines.push(line);
      added = true;
    }
    return added;
  }

  function renderMessages() {
    const box = $("chat");
    box.replaceChildren();
    if (!state.messages.length) {
      const p = document.createElement("p");
      p.className = "muted";
      p.textContent = state.connected ? "No messages yet." : "Not connected yet.";
      box.append(p);
    } else {
      for (const m of state.messages) {
        const row = document.createElement("div");
        row.className = "msg";
        const head = document.createElement("div");
        const who = document.createElement("span");
        who.className = "who";
        who.textContent = m.sender || "(unknown)";
        const meta = document.createElement("span");
        meta.className = "meta";
        meta.textContent = `#${m.seq}${m.at ? ` · ${new Date(m.at).toLocaleString()}` : ""}`;
        head.append(who, meta);
        const body = document.createElement("div");
        body.className = "text";
        body.textContent = m.text;
        row.append(head, body);
        box.append(row);
      }
    }
    $("chat-count").textContent = `${state.messages.length} message(s) · ${state.rawLines.length} line(s)`;
    box.scrollTop = box.scrollHeight;
  }

  async function refreshMessages() {
    state.messages = await parseRoomLines(state.rawLines, state.room);
    renderMessages();
  }

  function nextSeq(sender) {
    let max = 0n;
    for (const m of state.messages) {
      if (m.sender !== sender) continue;
      const s = BigInt(m.seq);
      if (s > max) max = s;
    }
    return max + 1n;
  }

  async function connect() {
    const session = ++state.session;
    if (state.pollTimer) {
      clearTimeout(state.pollTimer);
      state.pollTimer = null;
    }
    state.connected = false;
    setEnabled(false);
    try {
      await ensureCore();
      setStatus("Rust/WASM core loaded — connecting…");

      const inviteText = $("invite").value.trim() ||
        (location.hash ? decodeURIComponent(location.hash.slice(1)) : "");
      let invite = null;
      if (inviteText) {
        invite = await coreParseInvite(inviteText);
        if (!invite) throw new Error("that invite code/link could not be parsed");
      }
      let relay = normalizeRelay($("relay").value) || (invite ? invite.relay : DEFAULT_RELAY);
      let room = invite ? await coreDeriveRoom(invite.secret) : "";
      if (!room) {
        const raw = $("room").value.trim();
        if (!raw) throw new Error("paste an invite or enter a room ID/secret");
        if (/^[0-9a-f]{64}$/i.test(raw)) room = raw.toLowerCase();
        else room = await coreWitness(textEncoder.encode(raw));
      }
      if (!room) throw new Error("could not derive a room id");

      let sender = $("name").value.trim() || "guest";
      if (sender.length > 64) sender = sender.slice(0, 64);
      try { localStorage.setItem("freebuff2_chat_name", sender); } catch {}

      state.invite = invite;
      state.room = room;
      state.relay = relay;
      state.sender = sender;
      state.cursor = 0;
      state.rawLines = [];
      state.messages = [];
      state.seen.clear();
      state.pollFailures = 0;
      state.pollError = false;
      if (invite) {
        $("relay").value = invite.relay;
        $("room").value = room;
      }
      renderMessages();

      const res = await fetch(`${state.relay}/room/${encodeURIComponent(room)}?cursor=0`);
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const data = await res.json();
      if (!data || data.ok !== true) throw new Error((data && data.error) || "relay error");
      if (session !== state.session) return;
      state.cursor = Number.isFinite(data.cursor) ? data.cursor : 0;
      addRawLines(data.lines || []);
      await refreshMessages();
      state.connected = true;
      setEnabled(true);
      setStatus(`Connected · room ${room.slice(0, 12)}… · relay ${state.relay || location.origin}`, "ok");
      schedulePoll(session, 0);
    } catch (error) {
      if (session !== state.session) return;
      setStatus(`Connect failed: ${error.message}`, "err");
      renderMessages();
    }
  }

  function schedulePoll(session, delay) {
    if (session !== state.session || !state.connected) return;
    state.pollTimer = setTimeout(() => pollLoop(session), delay);
  }

  async function pollLoop(session) {
    if (session !== state.session || !state.connected) return;
    let arrived = 0;
    try {
      const res = await fetch(
        `${state.relay}/room/${encodeURIComponent(state.room)}?cursor=${state.cursor}&wait=20`
      );
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const data = await res.json();
      if (session !== state.session) return;
      if (!data || data.ok !== true) throw new Error((data && data.error) || "relay error");
      if (Number.isFinite(data.cursor)) state.cursor = data.cursor;
      const lines = Array.isArray(data.lines) ? data.lines : [];
      arrived = lines.length;
      if (addRawLines(lines)) await refreshMessages();
      if (state.pollError) {
        state.pollError = false;
        setStatus(`Connected · room ${state.room.slice(0, 12)}… · relay ${state.relay || location.origin}`, "ok");
      }
      state.pollFailures = 0;
    } catch (error) {
      if (session !== state.session) return;
      state.pollFailures += 1;
      state.pollError = true;
      setStatus(`Room poll failed: ${error.message}; retrying…`, "err");
    }
    if (session !== state.session || !state.connected) return;
    const delay = state.pollError
      ? Math.min(1000 * (2 ** Math.min(state.pollFailures, 4)), 15000)
      : arrived > 0 ? 50 : 250;
    schedulePoll(session, delay);
  }

  async function sendChat(event) {
    event.preventDefault();
    if (!state.connected || !state.room) return;
    const input = $("say");
    const text = input.value.trim();
    if (!text) return;
    const sender = state.sender;
    if (sender.length > 64) {
      setStatus("name is too long", "err");
      return;
    }
    const seq = nextSeq(sender);
    $("send").disabled = true;
    setStatus(`Sending #${seq}…`);
    try {
      const line = await coreEncodeChat(state.room, sender, seq, text);
      if (!line) throw new Error("WASM core returned an empty chat line");
      const headers = { "content-type": "text/plain" };
      if (state.invite && state.invite.code) headers["x-kant-invite"] = state.invite.code;
      const res = await fetch(`${state.relay}/room/${encodeURIComponent(state.room)}`, {
        method: "POST",
        headers,
        body: line,
      });
      let out = null;
      try { out = await res.json(); } catch {}
      if (!res.ok || !out || out.ok !== true) {
        throw new Error((out && out.error) || `HTTP ${res.status}`);
      }
      input.value = "";
      if (addRawLines([line])) await refreshMessages();
      setStatus(`Sent #${seq}` + (Number.isFinite(out.cursor) ? ` · cursor ${out.cursor}` : ""), "ok");
    } catch (error) {
      setStatus(`Send failed: ${error.message}`, "err");
    } finally {
      $("send").disabled = !state.connected;
      if (state.connected) input.focus();
    }
  }

  async function init() {
    setEnabled(false);
    renderMessages();
    let savedName = "";
    try { savedName = localStorage.getItem("freebuff2_chat_name") || ""; } catch {}
    $("name").value = savedName;

    const params = new URLSearchParams(location.search);
    if (params.get("relay")) $("relay").value = params.get("relay");
    if (params.get("room")) $("room").value = params.get("room");
    if (params.get("secret")) $("room").value = params.get("secret");
    if (params.get("invite")) $("invite").value = params.get("invite");

    $("connect-form").addEventListener("submit", (event) => {
      event.preventDefault();
      connect();
    });
    $("chat-form").addEventListener("submit", sendChat);

    try {
      await ensureCore();
      const coreHealth = readResult(core.exports, core.exports.core_health());
      setStatus("Rust/WASM core ready. Enter a relay + room, or paste an invite.", "muted");
      const health = JSON.parse(coreHealth || "{}");
      if (health.version) document.title = `Kant room chat — core ${health.version}`;
    } catch (error) {
      setStatus(`Could not load Rust/WASM core: ${error.message}`, "err");
      return;
    }

    const hash = location.hash ? decodeURIComponent(location.hash.slice(1)) : "";
    const inviteText = params.get("invite") || (hash ? hash : "");
    if (inviteText) {
      const invite = await coreParseInvite(inviteText);
      if (invite) {
        $("invite").value = inviteText;
        $("relay").value = invite.relay;
        $("room").value = await coreDeriveRoom(invite.secret);
        if (!savedName && invite.peer) $("name").value = invite.peer;
        connect();
      }
    } else if (params.get("room") || params.get("secret")) {
      connect();
    }
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
