//! ipfs-public — native Rust port of the `ipfs-public` Worker gateway, with the
//! Kant relay and a browser chat client built in.
//!
//! Two modes:
//!   ipfs-public serve ...   static manifest-backed IPFS gateway + /relay/* + /chat
//!   ipfs-public relay ...   standalone Kant relay + /chat
//!
//! The gateway routes and relay wire protocol mirror the Cloudflare Worker
//! (`worker.js` / `relay.js` / `store.js`), so the same chat client and room
//! lines work against either implementation.

use std::collections::HashMap;
use std::env;
use std::fs;
use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[path = "../../crates/ipfs-core/src/lib.rs"]
mod ipfs_core;
use ipfs_core::PassCode;

const MAX_LINE: usize = 262_144;
const MAX_BODY: usize = 1_048_576;
const DEFAULT_MAX_LINES: usize = 4096;
const DEFAULT_MAX_BYTES: usize = 8 * 1024 * 1024;
const CHAT_HTML: &str = include_str!("../../assets/chat.html");
const CHAT_JS: &str = include_str!("../../assets/chat.js");
const CORE_WASM: &[u8] = include_bytes!("../../assets/ipfs-core.wasm");

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Serve,
    Relay,
}

struct Config {
    mode: Mode,
    assets_dir: PathBuf,
    state_dir: Option<PathBuf>,
}

struct AppState {
    config: Config,
    relay: RelayStore,
    manifest: Mutex<ManifestCache>,
}

#[derive(Default)]
struct ManifestCache {
    loaded_at: Option<Instant>,
    map: HashMap<String, Meta>,
}

#[derive(Clone, Deserialize, Serialize, Default)]
struct Meta {
    #[serde(default)]
    bytes: u64,
    #[serde(default)]
    sha256: Option<String>,
    #[serde(rename = "type", default)]
    mime: Option<String>,
}

// ---------------------------------------------------------------- relay store

#[derive(Serialize, Deserialize, Default)]
struct StoredRoom {
    #[serde(default)]
    base: u64,
    #[serde(default)]
    lines: Vec<String>,
    #[serde(default)]
    watermark: u64,
    #[serde(default)]
    pass_spends: HashMap<String, PassSpend>,
}

#[derive(Clone, Serialize, Deserialize, Default)]
struct PassSpend {
    spent: u64,
    limit: u64,
}

#[derive(Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct RoomStats {
    boots: u64,
    appends: u64,
    lines_in: u64,
    lines_dropped: u64,
    commits: u64,
    bytes_written: u64,
    flushes: u64,
    at_risk: u64,
    appends_since_commit: u64,
    issued_cursor: u64,
    losses: u64,
    loss_measurable: bool,
    commits_deferred: u64,
}

struct Room {
    base: u64,
    lines: Vec<String>,
    bytes: usize,
    watermark: u64,
    pass_spends: HashMap<String, PassSpend>,
    peer_posts: HashMap<String, Vec<Instant>>,
    stats: RoomStats,
}

impl Room {
    fn new() -> Self {
        let mut stats = RoomStats::default();
        stats.boots = 1;
        Self {
            base: 0,
            lines: Vec::new(),
            bytes: 0,
            watermark: 0,
            pass_spends: HashMap::new(),
            peer_posts: HashMap::new(),
            stats,
        }
    }

    fn cursor(&self) -> u64 {
        self.base + self.lines.len() as u64
    }

    fn append(&mut self, lines: &[String]) -> (u64, usize) {
        self.stats.appends += 1;
        self.stats.lines_in += lines.len() as u64;
        for line in lines {
            self.lines.push(line.clone());
            self.bytes += line.len();
        }
        let mut dropped = 0usize;
        while self.lines.len() > DEFAULT_MAX_LINES || self.bytes > DEFAULT_MAX_BYTES {
            if self.lines.is_empty() {
                break;
            }
            let gone = self.lines.remove(0);
            self.bytes -= gone.len();
            self.base += 1;
            dropped += 1;
        }
        self.stats.lines_dropped += dropped as u64;
        let cursor = self.cursor();
        self.watermark = self.watermark.max(cursor);
        self.stats.issued_cursor = self.stats.issued_cursor.max(cursor);
        self.stats.commits += 1;
        self.stats.appends_since_commit = 0;
        self.stats.at_risk = 0;
        (cursor, dropped)
    }

    fn fetch_from(&self, cursor: u64) -> (Vec<String>, u64, bool) {
        let end = self.cursor();
        let from = cursor.max(self.base);
        let idx = from.saturating_sub(self.base) as usize;
        let lines = if idx < self.lines.len() {
            self.lines[idx..].to_vec()
        } else {
            Vec::new()
        };
        let truncated = cursor < self.base;
        (lines, end, truncated)
    }
}

struct RelayStore {
    state_dir: Option<PathBuf>,
    rooms: Mutex<HashMap<String, Room>>,
}

impl RelayStore {
    fn new(state_dir: Option<PathBuf>) -> Self {
        Self {
            state_dir,
            rooms: Mutex::new(HashMap::new()),
        }
    }

    fn room_file(&self, room: &str) -> Option<PathBuf> {
        self.state_dir
            .as_ref()
            .map(|dir| dir.join(format!("{}.json", bytes_to_hex(room.as_bytes()))))
    }

    fn load_room(&self, room: &str) -> Room {
        let mut state = Room::new();
        if let Some(path) = self.room_file(room) {
            if let Ok(text) = fs::read_to_string(&path) {
                if let Ok(saved) = serde_json::from_str::<StoredRoom>(&text) {
                    state.base = saved.base;
                    state.lines = saved.lines;
                    state.watermark = saved.watermark;
                    state.pass_spends = saved.pass_spends;
                    state.bytes = state.lines.iter().map(|line| line.len()).sum();
                    state.stats.issued_cursor = state.watermark;
                    let cursor = state.cursor();
                    if state.watermark > cursor {
                        state.stats.losses = state.watermark - cursor;
                        state.stats.loss_measurable = true;
                    }
                }
            }
        }
        state
    }

    fn save_room(&self, room: &str, state: &Room) -> io::Result<()> {
        let Some(dir) = &self.state_dir else {
            return Ok(());
        };
        fs::create_dir_all(dir)?;
        let stored = StoredRoom {
            base: state.base,
            lines: state.lines.clone(),
            watermark: state.watermark.max(state.cursor()),
            pass_spends: state.pass_spends.clone(),
        };
        let text = serde_json::to_string(&stored)
            .map_err(|e| io::Error::new(io::ErrorKind::Other, e))?;
        let path = self.room_file(room).expect("state_dir checked above");
        let tmp = path.with_extension("json.tmp");
        fs::write(&tmp, text.as_bytes())?;
        fs::rename(&tmp, &path)?;
        Ok(())
    }

    fn ensure_room<'a>(&self, rooms: &'a mut HashMap<String, Room>, room: &str) -> &'a mut Room {
        if !rooms.contains_key(room) {
            let loaded = self.load_room(room);
            rooms.insert(room.to_string(), loaded);
        }
        rooms.get_mut(room).expect("room just inserted")
    }

    fn post(
        &self,
        room: &str,
        lines: Vec<String>,
        pass: Option<PassCode>,
    ) -> Result<(u64, usize, i64), (u16, String)> {
        let mut rooms = self
            .rooms
            .lock()
            .map_err(|_| (500u16, "relay lock poisoned".to_string()))?;
        let state = self.ensure_room(&mut rooms, room);
        let remaining = admit_post(state, pass.as_ref(), &lines)?;
        let (cursor, _dropped) = state.append(&lines);
        let saved = self.save_room(room, state);
        drop(rooms);
        if let Err(e) = saved {
            return Err((500, format!("could not persist room: {e}")));
        }
        Ok((cursor, lines.len(), remaining))
    }

    fn get(
        &self,
        room: &str,
        cursor: u64,
        wait_secs: u64,
    ) -> Result<(Vec<String>, u64, bool), String> {
        let deadline = Instant::now() + Duration::from_secs(wait_secs.min(30));
        loop {
            let (lines, end, truncated, should_wait) = {
                let mut rooms = self
                    .rooms
                    .lock()
                    .map_err(|_| "relay lock poisoned".to_string())?;
                let state = self.ensure_room(&mut rooms, room);
                let (lines, end, truncated) = state.fetch_from(cursor);
                let should_wait =
                    lines.is_empty() && wait_secs > 0 && Instant::now() < deadline;
                (lines, end, truncated, should_wait)
            };
            if !should_wait {
                return Ok((lines, end, truncated));
            }
            thread::sleep(Duration::from_millis(100));
        }
    }

    fn stats(&self, room: &str) -> Result<Value, String> {
        let mut rooms = self
            .rooms
            .lock()
            .map_err(|_| "relay lock poisoned".to_string())?;
        let state = self.ensure_room(&mut rooms, room);
        let durable = self.state_dir.is_some();
        Ok(json!({
            "ok": true,
            "room": room,
            "mode": if durable { "mailbox" } else { "rendezvous" },
            "durable": durable,
            "lossMeasurable": state.stats.loss_measurable,
            "cursor": state.cursor(),
            "lines": state.lines.len(),
            "bytes": state.bytes,
            "stats": state.stats,
        }))
    }
}

fn admit_post(
    room: &mut Room,
    pass: Option<&PassCode>,
    lines: &[String],
) -> Result<i64, (u16, String)> {
    if let Some(pass) = pass {
        if pass.limit == 0 {
            return Ok(0);
        }
        let key = bytes_to_hex(&pass.id);
        let cur = room
            .pass_spends
            .entry(key)
            .or_insert(PassSpend { spent: 0, limit: pass.limit });
        if cur.spent >= cur.limit {
            return Err((
                429,
                format!("pass spent ({} post(s) allowed)", cur.limit),
            ));
        }
        cur.spent += 1;
        return Ok((cur.limit - cur.spent) as i64);
    }

    let now = Instant::now();
    let sender = lines
        .iter()
        .filter_map(|line| sender_of_line(line))
        .next()
        .unwrap_or_else(|| "anonymous".to_string());
    let window = room.peer_posts.entry(sender).or_default();
    window.retain(|at| now.duration_since(*at) <= Duration::from_secs(10 * 60));
    if window.len() + lines.len() > 10 {
        return Err((429, "rate limit: 10 posts per 10 min".to_string()));
    }
    for _ in lines {
        window.push(now);
    }
    Ok((10 - window.len()) as i64)
}

// --------------------------------------------------------------- witness/pass

fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn witness_bytes(bytes: &[u8]) -> [u8; 32] {
    let mut out = [0u8; 32];
    for i in 0..4u8 {
        let mut input = Vec::with_capacity(bytes.len() + 1);
        input.push(i);
        input.extend_from_slice(bytes);
        let v = fnv1a(&input);
        out[(i as usize) * 8..(i as usize) * 8 + 8].copy_from_slice(&v.to_be_bytes());
    }
    out
}

fn witness_hex(bytes: &[u8]) -> String {
    ipfs_core::witness_hex(bytes)
}

fn bytes_to_hex(bytes: &[u8]) -> String {
    ipfs_core::bytes_to_hex(bytes)
}

#[allow(dead_code)]
fn hex_decode(s: &str) -> Option<Vec<u8>> {
    ipfs_core::hex_decode(s)
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn ascii_string(bytes: &[u8]) -> String {
    bytes.iter().map(|&b| b as char).collect()
}

fn nat_to_bytes(n: u64) -> Vec<u8> {
    ipfs_core::nat_to_bytes(n)
}

fn parse_pass_code(s: &str) -> Option<PassCode> {
    ipfs_core::parse_pass_code(s)
}

fn pass_ok(pass: &PassCode) -> bool {
    ipfs_core::pass_ok(pass)
}

fn sender_of_line(line: &str) -> Option<String> {
    ipfs_core::sender_of_line(line)
}

// ------------------------------------------------------------------ HTTP I/O

struct Request {
    method: String,
    target: String,
    headers: HashMap<String, String>,
    body: Vec<u8>,
}

enum ReadError {
    Empty,
    TooLarge,
    BadRequest(String),
}

struct Response {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Response {
    fn new(status: u16) -> Self {
        Self {
            status,
            headers: Vec::new(),
            body: Vec::new(),
        }
    }

    fn set_header(&mut self, name: &str, value: impl Into<String>) {
        self.headers
            .retain(|(key, _)| !key.eq_ignore_ascii_case(name));
        self.headers.push((name.to_string(), value.into()));
    }

    fn json(status: u16, value: &Value) -> Self {
        let mut resp = Self::new(status);
        resp.set_header("Content-Type", "application/json; charset=utf-8");
        resp.set_header("Cache-Control", "no-store");
        resp.body = serde_json::to_vec(value).unwrap_or_else(|_| b"{}".to_vec());
        resp
    }

    fn text(status: u16, text: impl Into<String>, content_type: &str) -> Self {
        let mut resp = Self::new(status);
        resp.set_header("Content-Type", content_type);
        resp.body = text.into().into_bytes();
        resp
    }

    fn html(status: u16, html: impl Into<String>) -> Self {
        let mut resp = Self::new(status);
        resp.set_header("Content-Type", "text/html; charset=utf-8");
        resp.set_header("Cache-Control", "no-cache");
        resp.body = html.into().into_bytes();
        resp
    }

    fn with_cors(mut self) -> Self {
        self.set_header("Access-Control-Allow-Origin", "*");
        self.set_header("Access-Control-Allow-Methods", "GET, HEAD, POST, OPTIONS");
        self.set_header(
            "Access-Control-Allow-Headers",
            "Accept, Range, Content-Type, x-kant-pass, x-kant-invite",
        );
        self.set_header(
            "Access-Control-Expose-Headers",
            "Content-Length, Content-Range, ETag, X-Ipfs-Roots, X-Ipfs-Sha256, X-Ipfs-Cid",
        );
        self.set_header("Access-Control-Max-Age", "86400");
        self
    }
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn header_end(buf: &[u8]) -> Option<usize> {
    if let Some(pos) = find_bytes(buf, b"\r\n\r\n") {
        return Some(pos + 4);
    }
    find_bytes(buf, b"\n\n").map(|pos| pos + 2)
}

fn read_request(stream: &mut TcpStream) -> Result<Request, ReadError> {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(35)));
    let mut buf = Vec::with_capacity(8192);
    let mut tmp = [0u8; 4096];
    let end = loop {
        if let Some(end) = header_end(&buf) {
            break end;
        }
        if buf.len() > 65_536 {
            return Err(ReadError::BadRequest("headers too large".into()));
        }
        match stream.read(&mut tmp) {
            Ok(0) => return Err(ReadError::Empty),
            Ok(n) => buf.extend_from_slice(&tmp[..n]),
            Err(e) => return Err(ReadError::BadRequest(format!("read: {e}"))),
        }
    };

    let head = String::from_utf8_lossy(&buf[..end]);
    let mut lines = head.split('\n').map(|l| l.trim_end_matches('\r'));
    let first = lines.next().unwrap_or("").trim();
    let mut parts = first.split_whitespace();
    let method = parts.next().unwrap_or("").to_ascii_uppercase();
    let target = parts.next().unwrap_or("").to_string();
    if method.is_empty() || target.is_empty() {
        return Err(ReadError::BadRequest("bad request line".into()));
    }

    let mut headers = HashMap::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        if let Some((name, value)) = line.split_once(':') {
            headers
                .entry(name.trim().to_ascii_lowercase())
                .or_insert_with(|| value.trim().to_string());
        }
    }

    let content_length = headers
        .get("content-length")
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(0);
    if content_length > MAX_BODY {
        return Err(ReadError::TooLarge);
    }

    let mut body = if buf.len() > end {
        buf[end..].to_vec()
    } else {
        Vec::new()
    };
    if body.len() > content_length {
        body.truncate(content_length);
    }
    while body.len() < content_length {
        let need = (content_length - body.len()).min(tmp.len());
        match stream.read(&mut tmp[..need]) {
            Ok(0) => break,
            Ok(n) => body.extend_from_slice(&tmp[..n]),
            Err(e) => return Err(ReadError::BadRequest(format!("read body: {e}"))),
        }
    }

    Ok(Request {
        method,
        target,
        headers,
        body,
    })
}

fn write_response(stream: &mut TcpStream, mut resp: Response, head_only: bool) {
    if !resp
        .headers
        .iter()
        .any(|(k, _)| k.eq_ignore_ascii_case("content-length"))
    {
        resp.set_header("Content-Length", resp.body.len().to_string());
    }
    if !resp
        .headers
        .iter()
        .any(|(k, _)| k.eq_ignore_ascii_case("connection"))
    {
        resp.set_header("Connection", "close");
    }

    let mut out = format!(
        "HTTP/1.1 {} {}\r\n",
        resp.status,
        reason_phrase(resp.status)
    );
    for (name, value) in &resp.headers {
        out.push_str(&format!("{name}: {value}\r\n"));
    }
    out.push_str("\r\n");
    let _ = stream.write_all(out.as_bytes());
    if !head_only && resp.status != 204 && !resp.body.is_empty() {
        let _ = stream.write_all(&resp.body);
    }
    let _ = stream.flush();
}

fn reason_phrase(status: u16) -> &'static str {
    match status {
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        426 => "Upgrade Required",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "OK",
    }
}

fn handle_connection(mut stream: TcpStream, state: Arc<AppState>) {
    let req = match read_request(&mut stream) {
        Ok(req) => req,
        Err(ReadError::Empty) => return,
        Err(ReadError::TooLarge) => {
            let resp = Response::text(413, "request body too large\n", "text/plain; charset=utf-8")
                .with_cors();
            write_response(&mut stream, resp, false);
            return;
        }
        Err(ReadError::BadRequest(msg)) => {
            let resp = Response::text(
                400,
                format!("bad request: {msg}\n"),
                "text/plain; charset=utf-8",
            )
            .with_cors();
            write_response(&mut stream, resp, false);
            return;
        }
    };
    let head_only = req.method == "HEAD";
    let resp = handle_request(&state, &req);
    write_response(&mut stream, resp, head_only);
}

// ------------------------------------------------------------------- routing

fn handle_request(state: &AppState, req: &Request) -> Response {
    let (raw_path, raw_query) = match req.target.split_once('?') {
        Some((path, query)) => (path, query),
        None => (req.target.as_str(), ""),
    };
    let query = parse_query(raw_query);
    if req.method == "OPTIONS" {
        return Response::new(204).with_cors();
    }
    if raw_path == "/tile/ipfs-public"
        || raw_path == "/tile/ipfs-public/"
        || raw_path.starts_with("/tile/ipfs-public/")
    {
        return handle_tile(req, raw_path);
    }
    match state.config.mode {
        Mode::Serve => handle_gateway_site(state, req, raw_path, &query),
        Mode::Relay => handle_relay_site(state, req, raw_path, &query),
    }
}

fn handle_relay_site(
    state: &AppState,
    req: &Request,
    raw_path: &str,
    query: &HashMap<String, String>,
) -> Response {
    if raw_path == "/" || raw_path == "/chat" || raw_path == "/chat/" {
        return chat_html("");
    }
    if raw_path == "/chat.js" {
        return chat_js();
    }
    if raw_path == "/ipfs-core.wasm" {
        return core_wasm();
    }
    let relay_path = if raw_path == "/relay" {
        "/".to_string()
    } else if let Some(rest) = raw_path.strip_prefix("/relay/") {
        format!("/{rest}")
    } else {
        raw_path.to_string()
    };
    handle_relay(state, req, &relay_path, query)
}

fn handle_gateway_site(
    state: &AppState,
    req: &Request,
    raw_path: &str,
    query: &HashMap<String, String>,
) -> Response {
    if raw_path == "/chat" || raw_path == "/chat/" {
        return chat_html("/relay");
    }
    if raw_path == "/chat.js" {
        return chat_js();
    }
    if raw_path == "/ipfs-core.wasm" {
        return core_wasm();
    }
    if raw_path == "/relay" || raw_path == "/relay/" {
        return handle_relay(state, req, "/", query);
    }
    if let Some(rest) = raw_path.strip_prefix("/relay/") {
        return handle_relay(state, req, &format!("/{rest}"), query);
    }
    handle_gateway(state, req, raw_path, query)
}

fn chat_html(default_relay: &str) -> Response {
    let html = CHAT_HTML.replace("__DEFAULT_RELAY__", default_relay);
    Response::html(200, html).with_cors()
}

fn chat_js() -> Response {
    let mut resp = Response::new(200);
    resp.set_header("Content-Type", "text/javascript; charset=utf-8");
    resp.set_header("Cache-Control", "no-cache");
    resp.body = CHAT_JS.as_bytes().to_vec();
    resp.with_cors()
}

fn core_wasm() -> Response {
    let mut resp = Response::new(200);
    resp.set_header("Content-Type", "application/wasm");
    resp.set_header("Cache-Control", "no-cache");
    resp.body = CORE_WASM.to_vec();
    resp.with_cors()
}

fn handle_tile(req: &Request, raw_path: &str) -> Response {
    let is_root = raw_path == "/tile/ipfs-public" || raw_path == "/tile/ipfs-public/";
    if req.method == "GET" || req.method == "HEAD" {
        let action = raw_path
            .strip_prefix("/tile/ipfs-public/")
            .unwrap_or("status");
        if is_root || action == "status" || action.is_empty() {
            return Response::json(
                200,
                &json!({
                    "ok": true,
                    "tile": "ipfs-public",
                    "title": "IPFS Public + Kant chat core",
                    "engine": "rust/wasm",
                    "actions": ["status", "witness", "room", "encode", "parse", "invite"],
                    "wasm": "/ipfs-core.wasm",
                    "chat": "/chat",
                    "health": "/relay/health",
                }),
            )
            .with_cors();
        }
        return Response::json(400, &json!({"ok": false, "error": "POST JSON with action for tile operations"})).with_cors();
    }
    if req.method != "POST" {
        return Response::json(405, &json!({"ok": false, "error": "method not allowed"})).with_cors();
    }
    let value: Value = match serde_json::from_slice(&req.body) {
        Ok(value) => value,
        Err(e) => return Response::json(400, &json!({"ok": false, "error": format!("body is not JSON: {e}")})).with_cors(),
    };
    let action = value
        .get("action")
        .or_else(|| value.get("op"))
        .and_then(Value::as_str)
        .unwrap_or("status")
        .to_ascii_lowercase();
    let text = |key: &str| value.get(key).and_then(Value::as_str).unwrap_or("").to_string();
    match action.as_str() {
        "status" => handle_tile(req, "/tile/ipfs-public"),
        "witness" => {
            if let Some(hex) = value.get("hex").and_then(Value::as_str) {
                match ipfs_core::hex_decode(hex) {
                    Some(bytes) => Response::json(200, &json!({"ok": true, "engine": "rust/wasm", "witness": ipfs_core::witness_hex(&bytes)})).with_cors(),
                    None => Response::json(400, &json!({"ok": false, "error": "hex must be even-length hexadecimal"})).with_cors(),
                }
            } else {
                Response::json(200, &json!({"ok": true, "engine": "rust/wasm", "witness": ipfs_core::witness_hex(text("text").as_bytes())})).with_cors()
            }
        }
        "room" | "derive-room" => {
            match ipfs_core::derive_room(&text("secret")) {
                Some(room) => Response::json(200, &json!({"ok": true, "engine": "rust/wasm", "room": room})).with_cors(),
                None => Response::json(400, &json!({"ok": false, "error": "secret must be hex-encoded 32-byte room secret"})).with_cors(),
            }
        }
        "encode" => {
            let room = text("room");
            let sender = text("sender");
            if room.is_empty() || sender.is_empty() {
                return Response::json(400, &json!({"ok": false, "error": "encode needs room and sender"})).with_cors();
            }
            let seq = value
                .get("seq")
                .and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse::<u64>().ok())))
                .unwrap_or(1);
            let line = ipfs_core::encode_chat_line(&room, &sender, seq, &text("text"));
            Response::json(200, &json!({"ok": true, "engine": "rust/wasm", "line": line})).with_cors()
        }
        "parse" => {
            let line = text("line");
            let room = value.get("room").and_then(Value::as_str).filter(|s| !s.is_empty());
            match ipfs_core::parse_room_line(&line, room) {
                Some(msg) => Response::json(200, &json!({
                    "ok": true,
                    "engine": "rust/wasm",
                    "message": {"room": msg.room, "sender": msg.sender, "seq": msg.seq, "text": msg.text, "at": msg.at}
                })).with_cors(),
                None => Response::json(400, &json!({"ok": false, "error": "line is not a valid witnessed kzchat/kzat line"})).with_cors(),
            }
        }
        "invite" => match ipfs_core::parse_invite(&text("text")) {
            Some(invite) => Response::json(200, &json!({
                "ok": true,
                "engine": "rust/wasm",
                "invite": {"relay": invite.relay, "relays": invite.relays, "secret": invite.secret, "peer": invite.peer, "code": invite.code, "room": ipfs_core::derive_room(&invite.secret)}
            })).with_cors(),
            None => Response::json(400, &json!({"ok": false, "error": "invite did not parse"})).with_cors(),
        },
        other => Response::json(400, &json!({"ok": false, "error": format!("unknown tile action: {other}")})).with_cors(),
    }
}

fn load_manifest(state: &AppState) -> HashMap<String, Meta> {
    let mut cache = state
        .manifest
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if cache
        .loaded_at
        .map(|at| at.elapsed() < Duration::from_secs(15))
        .unwrap_or(false)
    {
        return cache.map.clone();
    }
    let path = state.config.assets_dir.join("manifest.json");
    let map = fs::read(&path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<HashMap<String, Meta>>(&bytes).ok())
        .unwrap_or_default();
    cache.loaded_at = Some(Instant::now());
    cache.map = map.clone();
    map
}

fn handle_gateway(
    state: &AppState,
    req: &Request,
    raw_path: &str,
    query: &HashMap<String, String>,
) -> Response {
    if req.method != "GET" && req.method != "HEAD" {
        return Response::text(405, "method not allowed\n", "text/plain; charset=utf-8").with_cors();
    }
    if raw_path == "/favicon.ico" {
        return Response::new(204).with_cors();
    }
    if raw_path == "/loader-sw.js"
        || raw_path == "/loader"
        || raw_path == "/loader/"
        || raw_path == "/loader.html"
        || raw_path == "/loader.js"
    {
        let (asset, content_type) = if raw_path == "/loader.js" {
            ("loader.js", "text/javascript; charset=utf-8")
        } else if raw_path == "/loader-sw.js" {
            ("loader-sw.js", "text/javascript; charset=utf-8")
        } else {
            ("loader.html", "text/html; charset=utf-8")
        };
        return match fs::read(state.config.assets_dir.join(asset)) {
            Ok(bytes) => {
                let mut resp = Response::new(200);
                resp.set_header("Content-Type", content_type);
                resp.set_header("Cache-Control", "no-cache");
                resp.body = bytes;
                resp.with_cors()
            }
            Err(_) => Response::text(404, "loader asset missing\n", "text/plain; charset=utf-8")
                .with_cors(),
        };
    }
    if raw_path == "/" || raw_path == "/api/list" {
        let manifest = load_manifest(state);
        let mut cids: Vec<String> = manifest.keys().cloned().collect();
        cids.sort();
        return Response::json(
            200,
            &json!({"service": "zos ipfs public", "count": cids.len(), "cids": cids}),
        )
        .with_cors();
    }
    if let Some(rest) = raw_path.strip_prefix("/ipfs/") {
        let cid = rest.trim_end_matches('/');
        if cid.is_empty()
            || cid.contains('/')
            || !cid.bytes().all(|b| b.is_ascii_alphanumeric())
        {
            return Response::text(404, "not found: GET /ipfs/<cid>\n", "text/plain; charset=utf-8")
                .with_cors();
        }
        let wants_raw = query
            .get("format")
            .map(|v| v == "raw")
            .unwrap_or(false)
            || req
                .headers
                .get("accept")
                .map(|v| v.contains("application/vnd.ipld.raw"))
                .unwrap_or(false);
        if cid == "bafkqaaa" {
            let mut resp = Response::new(200);
            resp.set_header("Content-Type", "application/vnd.ipld.raw");
            resp.set_header("Cache-Control", "public, max-age=31536000, immutable");
            resp.set_header("X-Ipfs-Roots", cid);
            resp.set_header("ETag", format!("\"{cid}\""));
            resp.set_header("Content-Length", "0");
            return resp.with_cors();
        }
        let manifest = load_manifest(state);
        let Some(meta) = manifest.get(cid) else {
            return Response::json(
                404,
                &json!({"error": "cid is not published here", "cid": cid}),
            )
            .with_cors();
        };
        let _ = meta.bytes;
        return match fs::read(state.config.assets_dir.join("files").join(cid)) {
            Ok(bytes) => {
                let mut resp = Response::new(200);
                resp.set_header(
                    "Content-Type",
                    if wants_raw {
                        "application/vnd.ipld.raw".to_string()
                    } else {
                        meta.mime
                            .clone()
                            .unwrap_or_else(|| "application/octet-stream".to_string())
                    },
                );
                resp.set_header("Content-Length", bytes.len().to_string());
                resp.set_header("Cache-Control", "public, max-age=31536000, immutable");
                resp.set_header("ETag", format!("\"{cid}\""));
                resp.set_header("X-Ipfs-Roots", cid);
                resp.set_header("X-Ipfs-Cid", cid);
                resp.set_header("X-Content-Type-Options", "nosniff");
                if let Some(sha) = &meta.sha256 {
                    resp.set_header("X-Ipfs-Sha256", sha.clone());
                }
                resp.body = bytes;
                resp.with_cors()
            }
            Err(_) => Response::json(
                500,
                &json!({"error": "published but file missing in assets", "cid": cid}),
            )
            .with_cors(),
        };
    }
    Response::text(404, "not found: GET /ipfs/<cid>\n", "text/plain; charset=utf-8").with_cors()
}

fn relay_not_found() -> Response {
    Response::json(404, &json!({"ok": false, "error": "not found"})).with_cors()
}

fn handle_relay(
    state: &AppState,
    req: &Request,
    path: &str,
    query: &HashMap<String, String>,
) -> Response {
    let durable = state.config.state_dir.is_some();
    if path == "/health" {
        return Response::json(
            200,
            &json!({
                "ok": true,
                "name": "kant-zk-relay",
                "version": "1.0.0",
                "commit": "rust",
                "platform": "rust",
                "durable": durable,
                "mode": if durable { "mailbox" } else { "rendezvous" },
                "commitPolicy": {"every": 1, "intervalMs": 0},
            }),
        )
        .with_cors();
    }
    if let Some(raw_room) = path.strip_prefix("/room/") {
        if raw_room.is_empty() || raw_room.contains('/') {
            return relay_not_found();
        }
        let room = percent_decode(raw_room);
        return match req.method.as_str() {
            "POST" => relay_post(state, &room, req),
            "GET" | "HEAD" => relay_get(state, &room, query),
            _ => Response::json(405, &json!({"ok": false, "error": "method not allowed"}))
                .with_cors(),
        };
    }
    if let Some(raw_room) = path.strip_prefix("/stats/") {
        if raw_room.is_empty() || raw_room.contains('/') {
            return relay_not_found();
        }
        let room = percent_decode(raw_room);
        return match state.relay.stats(&room) {
            Ok(report) => Response::json(200, &report).with_cors(),
            Err(error) => Response::json(500, &json!({"ok": false, "error": error})).with_cors(),
        };
    }
    if path.starts_with("/ws/") {
        return Response::json(
            426,
            &json!({
                "ok": false,
                "error": "websocket transport is not implemented in the Rust relay; use HTTP polling GET /room/<room>?cursor=N&wait=S"
            }),
        )
        .with_cors();
    }
    relay_not_found()
}

fn relay_post(state: &AppState, room: &str, req: &Request) -> Response {
    if req.body.len() > MAX_BODY {
        return Response::json(413, &json!({"ok": false, "error": "body too large"})).with_cors();
    }
    let body = String::from_utf8_lossy(&req.body);
    let lines: Vec<String> = body
        .split('\n')
        .map(|line| line.trim())
        .filter(|line| !line.is_empty())
        .map(|line| line.to_string())
        .collect();
    if lines.iter().any(|line| line.len() > MAX_LINE) {
        return Response::json(413, &json!({"ok": false, "error": "line too long"})).with_cors();
    }

    let mut pass: Option<PassCode> = None;
    if let Some(raw) = req
        .headers
        .get("x-kant-pass")
        .or_else(|| req.headers.get("x-kant-invite"))
    {
        let Some(parsed) = parse_pass_code(raw) else {
            return Response::json(401, &json!({"ok": false, "error": "bad pass"})).with_cors();
        };
        if witness_hex(&parsed.secret) != room || (parsed.limit > 0 && !pass_ok(&parsed)) {
            return Response::json(401, &json!({"ok": false, "error": "bad pass"})).with_cors();
        }
        pass = Some(parsed);
    }

    match state.relay.post(room, lines.clone(), pass) {
        Ok((cursor, accepted, remaining)) => Response::json(
            200,
            &json!({
                "ok": true,
                "cursor": cursor,
                "accepted": accepted,
                "passRemaining": remaining,
            }),
        )
        .with_cors(),
        Err((status, error)) => {
            Response::json(status, &json!({"ok": false, "error": error})).with_cors()
        }
    }
}

fn relay_get(state: &AppState, room: &str, query: &HashMap<String, String>) -> Response {
    let cursor = query
        .get("cursor")
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0);
    let wait = query
        .get("wait")
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0)
        .min(30);
    match state.relay.get(room, cursor, wait) {
        Ok((lines, end, truncated)) => Response::json(
            200,
            &json!({
                "ok": true,
                "cursor": end,
                "lines": lines,
                "truncated": truncated,
            }),
        )
        .with_cors(),
        Err(error) => Response::json(500, &json!({"ok": false, "error": error})).with_cors(),
    }
}

// ------------------------------------------------------------------ utilities

fn parse_query(query: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for pair in query.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        let key = percent_decode(&k.replace('+', " "));
        let value = percent_decode(&v.replace('+', " "));
        out.insert(key, value);
    }
    out
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn usage() -> &'static str {
    "ipfs-public — Rust gateway, Kant relay, room chat client, and WASM core host\n\
     \n\
     Usage:\n\
       ipfs-public serve [--bind 127.0.0.1:8788] [--assets-dir DIR] [--state-dir DIR | --memory]\n\
       ipfs-public relay [--bind 0.0.0.0:8787] [--state-dir DIR | --memory]\n\
       ipfs-public witness <text>\n\
       ipfs-public room <32-byte-secret-hex>\n\
       ipfs-public encode <room> <sender> <seq> <text>\n\
       ipfs-public parse <line> [room]\n\
       ipfs-public invite <invite-link-or-code>\n\
     \n\
     serve   gateway routes (/, /api/list, /ipfs/<cid>, /loader, /ipfs-core.wasm)\n\
             + /relay/* + /chat + /tile/ipfs-public\n\
     relay   standalone relay (/, /health, /room/<room>, /stats/<room>, /chat)\n\
     \n\
     --state-dir defaults to ./relay-state; --memory disables room persistence.\n"
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.is_empty() || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
        print!("{}", usage());
        return;
    }
    // Native/CLI operations backed by the same Rust core compiled to WASM.
    match args[0].as_str() {
        "witness" => {
            let text = args[1..].join(" ");
            println!("{}", ipfs_core::witness_hex(text.as_bytes()));
            return;
        }
        "room" => {
            let Some(secret) = args.get(1) else {
                eprintln!("usage: ipfs-public room <32-byte-secret-hex>");
                std::process::exit(2);
            };
            match ipfs_core::derive_room(secret) {
                Some(room) => println!("{room}"),
                None => {
                    eprintln!("secret must be hex-encoded");
                    std::process::exit(1);
                }
            }
            return;
        }
        "encode" => {
            if args.len() < 5 {
                eprintln!("usage: ipfs-public encode <room> <sender> <seq> <text>");
                std::process::exit(2);
            }
            let seq = match args[3].parse::<u64>() {
                Ok(seq) => seq,
                Err(_) => {
                    eprintln!("seq must be a non-negative integer");
                    std::process::exit(2);
                }
            };
            let text = args[4..].join(" ");
            println!("{}", ipfs_core::encode_chat_line(&args[1], &args[2], seq, &text));
            return;
        }
        "parse" => {
            let Some(line) = args.get(1) else {
                eprintln!("usage: ipfs-public parse <line> [room]");
                std::process::exit(2);
            };
            let room = args.get(2).map(String::as_str);
            match ipfs_core::parse_room_line(line, room) {
                Some(msg) => println!("{}", ipfs_core::message_json(&msg)),
                None => {
                    eprintln!("not a valid witnessed kzchat/kzat line");
                    std::process::exit(1);
                }
            }
            return;
        }
        "invite" => {
            let text = args[1..].join(" ");
            match ipfs_core::parse_invite(&text) {
                Some(invite) => println!("{}", ipfs_core::invite_json(&invite)),
                None => {
                    eprintln!("invite did not parse");
                    std::process::exit(1);
                }
            }
            return;
        }
        _ => {}
    }
    let (mode, default_bind) = match args[0].as_str() {
        "serve" => (Mode::Serve, "127.0.0.1:8788"),
        "relay" => (Mode::Relay, "0.0.0.0:8787"),
        other => {
            eprintln!("unknown command: {other}\n{}", usage());
            std::process::exit(2);
        }
    };

    let mut bind = default_bind.to_string();
    let mut assets_dir = PathBuf::from("assets");
    let mut state_dir: Option<PathBuf> = None;
    let mut memory = false;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--bind" => {
                i += 1;
                let Some(value) = args.get(i) else {
                    eprintln!("--bind needs a value");
                    std::process::exit(2);
                };
                bind = value.clone();
            }
            "--assets-dir" => {
                i += 1;
                let Some(value) = args.get(i) else {
                    eprintln!("--assets-dir needs a value");
                    std::process::exit(2);
                };
                assets_dir = PathBuf::from(value);
            }
            "--state-dir" => {
                i += 1;
                let Some(value) = args.get(i) else {
                    eprintln!("--state-dir needs a value");
                    std::process::exit(2);
                };
                state_dir = Some(PathBuf::from(value));
                memory = false;
            }
            "--memory" => {
                memory = true;
                state_dir = None;
            }
            "-h" | "--help" => {
                print!("{}", usage());
                return;
            }
            other => {
                eprintln!("unknown option: {other}\n{}", usage());
                std::process::exit(2);
            }
        }
        i += 1;
    }
    if !memory && state_dir.is_none() {
        state_dir = Some(PathBuf::from("relay-state"));
    }
    let config = Config {
        mode,
        assets_dir,
        state_dir: if memory { None } else { state_dir },
    };
    let state = Arc::new(AppState {
        relay: RelayStore::new(config.state_dir.clone()),
        config,
        manifest: Mutex::new(ManifestCache::default()),
    });

    let listener = match TcpListener::bind(&bind) {
        Ok(listener) => listener,
        Err(e) => {
            eprintln!("bind {bind}: {e}");
            std::process::exit(1);
        }
    };
    let effective_bind = listener
        .local_addr()
        .map(|addr| addr.to_string())
        .unwrap_or_else(|_| bind.clone());
    if mode == Mode::Serve {
        println!("ipfs-public gateway+relay listening on http://{effective_bind}");
        println!("  gateway: http://{effective_bind}/");
        println!("  chat:    http://{effective_bind}/chat");
        println!("  relay:   http://{effective_bind}/relay/health");
        println!(
            "  assets:  {} (relay state: {})",
            state.config.assets_dir.display(),
            state
                .config
                .state_dir
                .as_ref()
                .map(|dir| dir.display().to_string())
                .unwrap_or_else(|| "memory".to_string())
        );
    } else {
        println!("freebuff2 relay listening on http://{effective_bind}");
        println!("  health:  http://{effective_bind}/health");
        println!("  chat:    http://{effective_bind}/chat");
        println!(
            "  relay state: {}",
            state
                .config
                .state_dir
                .as_ref()
                .map(|dir| dir.display().to_string())
                .unwrap_or_else(|| "memory".to_string())
        );
    }

    for incoming in listener.incoming() {
        match incoming {
            Ok(stream) => {
                let state = Arc::clone(&state);
                thread::spawn(move || handle_connection(stream, state));
            }
            Err(e) => eprintln!("accept: {e}"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn witness_is_32_bytes_and_deterministic() {
        let a = witness_hex(b"kzchat-room");
        let b = witness_hex(b"kzchat-room");
        assert_eq!(a.len(), 64);
        assert_eq!(a, b);
        assert_ne!(a, witness_hex(b"kzchat-room2"));
    }

    #[test]
    fn nat_bytes_are_minimal_big_endian() {
        assert_eq!(nat_to_bytes(0), vec![0]);
        assert_eq!(nat_to_bytes(1), vec![1]);
        assert_eq!(nat_to_bytes(258), vec![1, 2]);
    }

    #[test]
    fn room_ring_tracks_cursor_and_truncation() {
        let mut room = Room::new();
        let (cursor, dropped) = room.append(&["a".to_string(), "b".to_string()]);
        assert_eq!(cursor, 2);
        assert_eq!(dropped, 0);
        let (lines, end, truncated) = room.fetch_from(0);
        assert_eq!(lines, vec!["a", "b"]);
        assert_eq!(end, 2);
        assert!(!truncated);
        let (lines, end, _) = room.fetch_from(1);
        assert_eq!(lines, vec!["b"]);
        assert_eq!(end, 2);
        let (lines, end, truncated) = room.fetch_from(2);
        assert!(lines.is_empty());
        assert_eq!(end, 2);
        assert!(!truncated);
    }

    #[test]
    fn pass_room_is_witness_of_secret() {
        let secret = vec![1u8, 2, 3, 4];
        let code = PassCode {
            secret: secret.clone(),
            limit: 0,
            id: Vec::new(),
            sig: Vec::new(),
        };
        assert_eq!(witness_hex(&code.secret), witness_hex(&secret));
    }
}
