//! Shared Kant room/chat/relay core for freebuff2.
//!
//! The same source compiles:
//! - natively into the `ipfs-public` server, CLI and `zos-ipfs-public` plugin;
//! - to `wasm32-unknown-unknown` for the browser chat client and worker/tile
//!   consumers, via the `core_*` C ABI below.
//!
//! Zero dependencies, so it builds without a registry and works on every target.

use std::borrow::Cow;

pub const CORE_VERSION: &str = "0.1.0";

// ------------------------------------------------------------------ bytes/hex

pub fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

pub fn witness_bytes(bytes: &[u8]) -> [u8; 32] {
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

pub fn witness_hex(bytes: &[u8]) -> String {
    bytes_to_hex(&witness_bytes(bytes))
}

pub fn bytes_to_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

pub fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub fn hex_decode(s: &str) -> Option<Vec<u8>> {
    let b = s.as_bytes();
    if b.len() % 2 != 0 || !b.iter().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    let mut out = Vec::with_capacity(b.len() / 2);
    for pair in b.chunks(2) {
        let hi = hex_val(pair[0])?;
        let lo = hex_val(pair[1])?;
        out.push((hi << 4) | lo);
    }
    Some(out)
}

pub fn ascii_string(bytes: &[u8]) -> String {
    bytes.iter().map(|&b| b as char).collect()
}

fn field_bytes(s: &str) -> Vec<u8> {
    // Matches loader.js `asciiBytes(s)` (charCodeAt(i) & 0xff) for BMP text.
    s.chars().map(|c| (c as u32 & 0xff) as u8).collect()
}

pub fn nat_to_bytes(mut n: u64) -> Vec<u8> {
    let mut out = Vec::new();
    loop {
        out.push((n & 0xff) as u8);
        n >>= 8;
        if n == 0 {
            break;
        }
    }
    out.reverse();
    out
}

pub fn nat_bytes_to_u64(bytes: &[u8]) -> Option<u64> {
    let mut n = 0u64;
    for &b in bytes {
        n = n.checked_mul(256)?.checked_add(b as u64)?;
    }
    Some(n)
}

pub fn bytes_to_decimal(bytes: &[u8]) -> String {
    let mut digits = vec![0u8; 1];
    for &b in bytes {
        let mut carry = b as u32;
        for d in digits.iter_mut() {
            let value = (*d as u32) * 256 + carry;
            *d = (value % 10) as u8;
            carry = value / 10;
        }
        while carry > 0 {
            digits.push((carry % 10) as u8);
            carry /= 10;
        }
    }
    while digits.len() > 1 && *digits.last().unwrap() == 0 {
        digits.pop();
    }
    digits.iter().rev().map(|d| (b'0' + *d) as char).collect()
}

// ------------------------------------------------------------- invites / rooms

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Invite {
    pub relay: String,
    pub relays: Vec<String>,
    /// 32-byte room secret as lowercase hex.
    pub secret: String,
    pub peer: String,
    pub code: String,
}

fn valid_http_url(s: &str) -> bool {
    s.starts_with("http://") || s.starts_with("https://")
}

fn percent_decode_simple(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let (Some(hi), Some(lo)) = (hex_val(b[i + 1]), hex_val(b[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(if b[i] == b'+' { b' ' } else { b[i] });
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn is_invite_code_char(b: u8) -> bool {
    matches!(b, b'0'..=b'9' | b'a'..=b'f' | b':')
}

pub fn parse_invite(text: &str) -> Option<Invite> {
    let trimmed = text.trim();
    let s = match trimmed.rfind('#') {
        Some(i) => &trimmed[i + 1..],
        None => trimmed,
    };
    let bytes = s.as_bytes();
    let mut code: Option<&str> = None;
    let mut i = 0;
    while i < bytes.len() {
        if is_invite_code_char(bytes[i]) {
            let start = i;
            while i < bytes.len() && is_invite_code_char(bytes[i]) {
                i += 1;
            }
            if i - start >= 20 {
                code = Some(&s[start..i]);
                break;
            }
        } else {
            i += 1;
        }
    }
    let code = code?;
    let raw_parts: Vec<&str> = code.split(':').collect();
    if raw_parts.len() < 4 {
        return None;
    }
    let parts: Option<Vec<Vec<u8>>> = raw_parts.iter().map(|p| hex_decode(p)).collect();
    let parts = parts?;
    if ascii_string(&parts[0]) != "kzinvite" {
        return None;
    }
    let relay = ascii_string(&parts[1])
        .trim_end_matches('/')
        .to_string();
    if relay.is_empty() || !valid_http_url(&relay) {
        return None;
    }
    if parts[2].len() != 32 {
        return None;
    }
    let secret = bytes_to_hex(&parts[2]);
    let peer = ascii_string(&parts[3]);
    if peer.is_empty() {
        return None;
    }
    let mut relays = vec![relay.clone()];
    for part in parts.iter().skip(4) {
        let r = ascii_string(part).trim_end_matches('/').to_string();
        if !r.is_empty() && r != relay && valid_http_url(&r) && !relays.contains(&r) {
            relays.push(r);
        }
    }
    if let Some(qpos) = trimmed.find('?') {
        let query = trimmed[qpos + 1..].split('#').next().unwrap_or("");
        for pair in query.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                if k == "relays" {
                    for r in percent_decode_simple(v).split(',') {
                        let r = r.trim().trim_end_matches('/').to_string();
                        if !r.is_empty() && valid_http_url(&r) && !relays.contains(&r) {
                            relays.push(r);
                        }
                    }
                }
            }
        }
    }
    Some(Invite {
        relay,
        relays,
        secret,
        peer,
        code: code.to_string(),
    })
}

pub fn derive_room(secret_hex: &str) -> Option<String> {
    let secret = hex_decode(secret_hex)?;
    Some(witness_hex(&secret))
}

// ---------------------------------------------------------------- room lines

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChatMessage {
    pub room: String,
    pub sender: String,
    /// Decimal sequence string, preserving the original natural number bytes.
    pub seq: String,
    pub text: String,
    pub at: Option<u64>,
}

fn msg_core_parts(room: &str, sender: &str, seq_bytes: &[u8], body: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(room.len() + sender.len() + seq_bytes.len() + body.len() + 3);
    out.extend_from_slice(&field_bytes(room));
    out.push(0);
    out.extend_from_slice(&field_bytes(sender));
    out.push(0);
    out.extend_from_slice(seq_bytes);
    out.push(0);
    out.extend_from_slice(body);
    out
}

pub fn encode_chat_line_bytes(room: &str, sender: &str, seq: u64, body: &[u8]) -> String {
    let seq_bytes = nat_to_bytes(seq);
    let witness = witness_hex(&msg_core_parts(room, sender, &seq_bytes, body));
    [
        bytes_to_hex(&field_bytes("kzchat")),
        bytes_to_hex(&field_bytes(room)),
        bytes_to_hex(&field_bytes(sender)),
        bytes_to_hex(&seq_bytes),
        bytes_to_hex(body),
        bytes_to_hex(witness.as_bytes()),
    ]
    .join(":")
}

pub fn encode_chat_line(room: &str, sender: &str, seq: u64, text: &str) -> String {
    encode_chat_line_bytes(room, sender, seq, text.as_bytes())
}

pub fn parse_room_line(line: &str, room: Option<&str>) -> Option<ChatMessage> {
    let env: Option<Vec<Vec<u8>>> = line.split(':').map(hex_decode).collect();
    let env = env?;
    if env.len() < 6 {
        return None;
    }
    let tag = ascii_string(&env[0]);
    if tag != "kzchat" && tag != "kzat" {
        return None;
    }
    let msg_room = ascii_string(&env[1]);
    if let Some(expected) = room {
        if !expected.is_empty() && msg_room != expected {
            return None;
        }
    }
    let sender = ascii_string(&env[2]);
    let seq_bytes = env[3].clone();
    let body = env[4].clone();
    if tag == "kzchat" && env.len() == 6 {
        let witness = ascii_string(&env[5]);
        if witness_hex(&msg_core_parts(&msg_room, &sender, &seq_bytes, &body)) != witness {
            return None;
        }
        return Some(ChatMessage {
            room: msg_room,
            sender,
            seq: bytes_to_decimal(&seq_bytes),
            text: String::from_utf8_lossy(&body).into_owned(),
            at: None,
        });
    }
    if tag == "kzat" && env.len() == 7 {
        let at = nat_bytes_to_u64(&env[5])?;
        let witness = ascii_string(&env[6]);
        let mut core = Vec::new();
        core.extend_from_slice(&field_bytes("kzat"));
        core.push(0);
        core.extend_from_slice(&msg_core_parts(&msg_room, &sender, &seq_bytes, &body));
        core.push(0);
        core.extend_from_slice(&nat_to_bytes(at));
        if witness_hex(&core) != witness {
            return None;
        }
        return Some(ChatMessage {
            room: msg_room,
            sender,
            seq: bytes_to_decimal(&seq_bytes),
            text: String::from_utf8_lossy(&body).into_owned(),
            at: Some(at),
        });
    }
    None
}

// --------------------------------------------------------------------- passes

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PassCode {
    pub secret: Vec<u8>,
    pub limit: u64,
    pub id: Vec<u8>,
    pub sig: Vec<u8>,
}

pub fn parse_pass_code(s: &str) -> Option<PassCode> {
    let parts: Vec<&str> = s.split(':').collect();
    if parts.len() < 4 {
        return None;
    }
    let tag = ascii_string(&hex_decode(parts[0])?);
    let _relay = hex_decode(parts[1])?;
    let secret = hex_decode(parts[2])?;
    if tag == "kzinvite" {
        return Some(PassCode {
            secret,
            limit: 0,
            id: Vec::new(),
            sig: Vec::new(),
        });
    }
    if tag != "kzpass" || parts.len() < 7 {
        return None;
    }
    let n = parts.len();
    let limit_f = hex_decode(parts[n - 3])?;
    let id = hex_decode(parts[n - 2])?;
    let sig = hex_decode(parts[n - 1])?;
    let limit = limit_f
        .iter()
        .fold(0u64, |a, &b| a.saturating_mul(256).saturating_add(b as u64));
    if limit < 1 || id.len() != 16 || sig.len() != 32 {
        return None;
    }
    Some(PassCode {
        secret,
        limit,
        id,
        sig,
    })
}

pub fn pass_ok(pass: &PassCode) -> bool {
    let mut input = Vec::with_capacity(pass.secret.len() + pass.id.len() + 12);
    input.extend_from_slice(&pass.secret);
    input.push(0);
    input.extend_from_slice(&pass.id);
    input.push(0);
    input.extend_from_slice(&nat_to_bytes(pass.limit));
    witness_hex(&input) == bytes_to_hex(&pass.sig)
}

pub fn pass_room(pass: &PassCode) -> String {
    witness_hex(&pass.secret)
}

pub fn sender_of_line(line: &str) -> Option<String> {
    let parts: Vec<&str> = line.split(':').collect();
    if parts.len() < 4 {
        return None;
    }
    if ascii_string(&hex_decode(parts[0])?) != "kzchat" {
        return None;
    }
    let sender = ascii_string(&hex_decode(parts[2])?);
    if sender.is_empty() {
        None
    } else {
        Some(sender)
    }
}

// -------------------------------------------------------------------- json

fn json_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

pub fn invite_json(invite: &Invite) -> String {
    let relays: Vec<String> = invite.relays.iter().map(|r| json_string(r)).collect();
    format!(
        "{{\"relay\":{},\"relays\":[{}],\"secret\":{},\"peer\":{},\"code\":{}}}",
        json_string(&invite.relay),
        relays.join(","),
        json_string(&invite.secret),
        json_string(&invite.peer),
        json_string(&invite.code)
    )
}

pub fn message_json(msg: &ChatMessage) -> String {
    let at = match msg.at {
        Some(at) => at.to_string(),
        None => "null".to_string(),
    };
    format!(
        "{{\"room\":{},\"sender\":{},\"seq\":{},\"text\":{},\"at\":{}}}",
        json_string(&msg.room),
        json_string(&msg.sender),
        json_string(&msg.seq),
        json_string(&msg.text),
        at
    )
}

// ------------------------------------------------------------------ wasm ABI

fn return_payload(payload: &[u8]) -> *mut u8 {
    let total = 8 + payload.len();
    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(&(total as u64).to_le_bytes());
    out.extend_from_slice(payload);
    let boxed = out.into_boxed_slice();
    Box::into_raw(boxed) as *mut u8
}

fn read_bytes<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if ptr.is_null() || len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(ptr, len) }
    }
}

fn read_str<'a>(ptr: *const u8, len: usize) -> Option<Cow<'a, str>> {
    if ptr.is_null() || len == 0 {
        return Some(Cow::Borrowed(""));
    }
    Some(String::from_utf8_lossy(unsafe {
        std::slice::from_raw_parts(ptr, len)
    }))
}

#[no_mangle]
pub extern "C" fn core_alloc(len: usize) -> *mut u8 {
    let n = len.max(1);
    let boxed = vec![0u8; n].into_boxed_slice();
    Box::into_raw(boxed) as *mut u8
}

#[no_mangle]
pub extern "C" fn core_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        let slice = std::ptr::slice_from_raw_parts_mut(ptr, len);
        unsafe {
            drop(Box::from_raw(slice));
        }
    }
}

#[no_mangle]
pub extern "C" fn core_health() -> *mut u8 {
    return_payload(
        format!(
            "{{\"ok\":true,\"name\":\"ipfs-core\",\"version\":\"{}\",\"engine\":\"rust/wasm\"}}",
            CORE_VERSION
        )
        .as_bytes(),
    )
}

#[no_mangle]
pub extern "C" fn core_witness(ptr: *const u8, len: usize) -> *mut u8 {
    let bytes = read_bytes(ptr, len);
    return_payload(witness_hex(bytes).as_bytes())
}

#[no_mangle]
pub extern "C" fn core_derive_room(ptr: *const u8, len: usize) -> *mut u8 {
    let Some(secret) = read_str(ptr, len) else {
        return return_payload(b"");
    };
    match derive_room(&secret) {
        Some(room) => return_payload(room.as_bytes()),
        None => return_payload(b""),
    }
}

#[no_mangle]
pub extern "C" fn core_encode_chat(
    room_ptr: *const u8,
    room_len: usize,
    sender_ptr: *const u8,
    sender_len: usize,
    seq: u64,
    body_ptr: *const u8,
    body_len: usize,
) -> *mut u8 {
    let Some(room) = read_str(room_ptr, room_len) else {
        return return_payload(b"");
    };
    let Some(sender) = read_str(sender_ptr, sender_len) else {
        return return_payload(b"");
    };
    let body = read_bytes(body_ptr, body_len);
    let line = encode_chat_line_bytes(&room, &sender, seq, body);
    return_payload(line.as_bytes())
}

#[no_mangle]
pub extern "C" fn core_parse_room_line(
    line_ptr: *const u8,
    line_len: usize,
    room_ptr: *const u8,
    room_len: usize,
) -> *mut u8 {
    let Some(line) = read_str(line_ptr, line_len) else {
        return return_payload(b"");
    };
    let room_cow = read_str(room_ptr, room_len);
    let room = room_cow
        .as_deref()
        .filter(|r| !r.is_empty());
    match parse_room_line(&line, room) {
        Some(msg) => return_payload(message_json(&msg).as_bytes()),
        None => return_payload(b""),
    }
}

#[no_mangle]
pub extern "C" fn core_parse_invite(ptr: *const u8, len: usize) -> *mut u8 {
    let Some(text) = read_str(ptr, len) else {
        return return_payload(b"");
    };
    match parse_invite(&text) {
        Some(invite) => return_payload(invite_json(&invite).as_bytes()),
        None => return_payload(b""),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn witness_is_stable_and_room_derivation_works() {
        let w = witness_hex(b"kzchat-room");
        assert_eq!(w.len(), 64);
        let secret = "01020304";
        let room = derive_room(secret).unwrap();
        assert_eq!(room, witness_hex(&[1, 2, 3, 4]));
    }

    #[test]
    fn chat_line_roundtrip() {
        let room = witness_hex(b"secret");
        let line = encode_chat_line(&room, "alice", 7, "hello room");
        let msg = parse_room_line(&line, Some(&room)).unwrap();
        assert_eq!(msg.sender, "alice");
        assert_eq!(msg.seq, "7");
        assert_eq!(msg.text, "hello room");
        let tampered = format!("{}0", &line[..line.len() - 1]);
        assert!(parse_room_line(&tampered, Some(&room)).is_none());
    }

    #[test]
    fn invite_parses_and_derives_room() {
        let relay = "https://relay.example.com/relay";
        let secret = [7u8; 32];
        let secret_hex = bytes_to_hex(&secret);
        let code = [
            bytes_to_hex(&field_bytes("kzinvite")),
            bytes_to_hex(&field_bytes(relay)),
            secret_hex.clone(),
            bytes_to_hex(&field_bytes("alice")),
        ]
        .join(":");
        let url = format!("https://pages.example/chat#{code}");
        let invite = parse_invite(&url).unwrap();
        assert_eq!(invite.relay, "https://relay.example.com/relay");
        assert_eq!(invite.peer, "alice");
        assert_eq!(invite.code, code);
        assert_eq!(derive_room(&invite.secret).unwrap(), witness_hex(&secret));
    }

    #[test]
    fn natural_numbers_roundtrip() {
        assert_eq!(nat_to_bytes(0), vec![0]);
        assert_eq!(nat_to_bytes(258), vec![1, 2]);
        assert_eq!(nat_bytes_to_u64(&[1, 2]), Some(258));
        assert_eq!(bytes_to_decimal(&[1, 2]), "258");
    }
}
