//! ZOS FFI plugin exposing the freebuff2 shared Rust/WASM core.
//!
//! The same operations are available through `ipfs-public` CLI/server and via
//! `/ipfs-core.wasm` in the browser. This cdylib adds the standard `zos_plugin_*`
//! lifecycle/FFI exports used by `zos-cli`/`zos-server` plugins.

#[path = "../../ipfs-core/src/lib.rs"]
mod ipfs_core;

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};

use serde_json::{json, Map, Value};

const NAME: &str = "zos-ipfs-public";
const VERSION: &str = "0.1.0";
const DESCRIPTION: &str = "zos-ipfs-public — Kant room chat/witness/relay core (shared Rust/WASM crate)";
const OPERATIONS: &[&str] = &["status", "about", "witness", "room", "encode", "parse", "invite", "tile"];

#[derive(Clone, Debug, Default)]
pub struct Config {
    raw: String,
}

fn build_config(raw: &str) -> Result<Config, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Config::default());
    }
    let value: Value = serde_json::from_str(trimmed).map_err(|e| format!("config is not JSON: {e}"))?;
    if !value.is_object() {
        return Err("config is not an object".to_string());
    }
    Ok(Config { raw: trimmed.to_string() })
}

fn input_object(input: &str) -> Result<Map<String, Value>, String> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Ok(Map::new());
    }
    let value: Value = serde_json::from_str(trimmed).map_err(|e| format!("input is not JSON: {e}"))?;
    match value {
        Value::Object(map) => Ok(map),
        Value::Null => Ok(Map::new()),
        other => Err(format!("input must be a JSON object, got {other}")),
    }
}

fn input_text(map: &Map<String, Value>, key: &str) -> String {
    map.get(key)
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_default()
}

fn run(_config: &Config, operation: &str, input: &str) -> Result<Value, String> {
    let op = operation.trim().to_ascii_lowercase();
    let map = input_object(input)?;
    match op.as_str() {
        "about" | "status" => Ok(json!({
            "ok": true,
            "plugin": NAME,
            "version": VERSION,
            "description": DESCRIPTION,
            "core": "ipfs-core",
            "core_version": ipfs_core::CORE_VERSION,
            "engine": "rust (native cdylib + wasm32-unknown-unknown)",
            "operations": OPERATIONS,
            "wasm_asset": "assets/ipfs-core.wasm",
            "wasm_exports": ["core_witness", "core_derive_room", "core_encode_chat", "core_parse_room_line", "core_parse_invite", "core_health"],
        })),
        "witness" => {
            let text = input_text(&map, "text");
            let output = if let Some(hex) = map.get("hex").and_then(Value::as_str) {
                let bytes = ipfs_core::hex_decode(hex)
                    .ok_or_else(|| "hex must be even-length hexadecimal".to_string())?;
                ipfs_core::witness_hex(&bytes)
            } else {
                ipfs_core::witness_hex(text.as_bytes())
            };
            Ok(json!({"ok": true, "witness": output}))
        }
        "room" | "derive-room" => {
            let secret = input_text(&map, "secret");
            let room = ipfs_core::derive_room(&secret)
                .ok_or_else(|| "secret must be a hex-encoded 32-byte room secret".to_string())?;
            Ok(json!({"ok": true, "secret": secret.to_ascii_lowercase(), "room": room}))
        }
        "encode" => {
            let room = input_text(&map, "room");
            let sender = input_text(&map, "sender");
            let text = input_text(&map, "text");
            if room.is_empty() || sender.is_empty() {
                return Err("encode needs room and sender".to_string());
            }
            let seq = map.get("seq").and_then(|v| {
                v.as_u64()
                    .or_else(|| v.as_str().and_then(|s| s.parse::<u64>().ok()))
            }).unwrap_or(1);
            let line = ipfs_core::encode_chat_line(&room, &sender, seq, &text);
            Ok(json!({"ok": true, "line": line, "room": room, "sender": sender, "seq": seq}))
        }
        "parse" => {
            let line = input_text(&map, "line");
            if line.is_empty() {
                return Err("parse needs a line".to_string());
            }
            let room = map.get("room").and_then(Value::as_str).filter(|s| !s.is_empty());
            let msg = ipfs_core::parse_room_line(&line, room)
                .ok_or_else(|| "line is not a valid witnessed kzchat/kzat line".to_string())?;
            Ok(json!({
                "ok": true,
                "message": {
                    "room": msg.room,
                    "sender": msg.sender,
                    "seq": msg.seq,
                    "text": msg.text,
                    "at": msg.at,
                }
            }))
        }
        "invite" => {
            let text = input_text(&map, "text");
            let invite = ipfs_core::parse_invite(&text)
                .ok_or_else(|| "invite did not parse".to_string())?;
            Ok(json!({
                "ok": true,
                "invite": {
                    "relay": invite.relay,
                    "relays": invite.relays,
                    "secret": invite.secret,
                    "peer": invite.peer,
                    "code": invite.code,
                    "room": ipfs_core::derive_room(&invite.secret),
                }
            }))
        }
        "tile" => Ok(json!({
            "ok": true,
            "tile": "ipfs-public",
            "title": "IPFS Public + Kant chat core",
            "engine": "rust/wasm",
            "actions": ["status", "witness", "room", "encode", "parse", "invite"],
            "chat": "/chat",
            "health": "/relay/health",
        })),
        other => Err(format!(
            "unknown operation '{other}' (expected one of: {})",
            OPERATIONS.join(", ")
        )),
    }
}

// ------------------------------------------------------------------- FFI

const NAME_C: &[u8] = b"zos-ipfs-public\0";
const VERSION_C: &[u8] = b"0.1.0\0";
const DESCRIPTION_C: &[u8] = b"zos-ipfs-public \xe2\x80\x94 Kant room chat/witness/relay core (shared Rust/WASM crate)\0";

#[no_mangle]
pub extern "C" fn zos_plugin_name() -> *const c_char {
    NAME_C.as_ptr() as *const c_char
}

#[no_mangle]
pub extern "C" fn zos_plugin_version() -> *const c_char {
    VERSION_C.as_ptr() as *const c_char
}

#[no_mangle]
pub extern "C" fn zos_plugin_description() -> *const c_char {
    DESCRIPTION_C.as_ptr() as *const c_char
}

#[no_mangle]
pub extern "C" fn zos_plugin_init(config_json: *const c_char) -> *mut c_void {
    let result = std::panic::catch_unwind(|| {
        let raw = read_string(config_json);
        build_config(&raw)
    });
    match result {
        Ok(Ok(config)) => Box::into_raw(Box::new(config)) as *mut c_void,
        Ok(Err(e)) => {
            eprintln!("{NAME}: init refused: {e}");
            std::ptr::null_mut()
        }
        Err(_) => {
            eprintln!("{NAME}: init panicked");
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn zos_plugin_destroy(handle: *mut c_void) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle as *mut Config) });
    }
}

#[no_mangle]
pub extern "C" fn zos_plugin_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(unsafe { CString::from_raw(ptr) });
    }
}

#[no_mangle]
pub extern "C" fn zos_plugin_invoke(
    handle: *mut c_void,
    operation: *const c_char,
    input: *const c_char,
) -> *mut c_char {
    let answer = std::panic::catch_unwind(|| {
        if handle.is_null() {
            return json!({"ok": false, "error": "no handle: zos_plugin_init refused config"});
        }
        let config = unsafe { &*(handle as *const Config) };
        let operation = read_string(operation);
        let input = read_string(input);
        match run(config, &operation, &input) {
            Ok(value) => value,
            Err(e) => json!({"ok": false, "error": e}),
        }
    })
    .unwrap_or_else(|_| json!({"ok": false, "error": "the plugin panicked; no answer"}));

    match CString::new(answer.to_string()) {
        Ok(text) => text.into_raw(),
        Err(_) => CString::new(r#"{"ok":false,"error":"answer contains a NUL"}"#)
            .expect("literal")
            .into_raw(),
    }
}

fn read_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn witness_and_encode_parse_roundtrip() {
        let cfg = Config::default();
        let witness = run(&cfg, "witness", r#"{"text":"hello"}"#).unwrap();
        assert_eq!(witness["witness"].as_str().unwrap().len(), 64);
        let room = run(&cfg, "witness", r#"{"hex":"01020304"}"#).unwrap();
        let room_hex = room["witness"].as_str().unwrap().to_string();
        let encoded = run(
            &cfg,
            "encode",
            &json!({"room": room_hex, "sender": "alice", "seq": 3, "text": "hi"}).to_string(),
        )
        .unwrap();
        let line = encoded["line"].as_str().unwrap();
        let parsed = run(&cfg, "parse", &json!({"line": line, "room": room_hex}).to_string()).unwrap();
        assert_eq!(parsed["message"]["text"], "hi");
    }

    #[test]
    fn unknown_operation_is_reported() {
        let err = run(&Config::default(), "nope", "{}").unwrap_err();
        assert!(err.contains("unknown operation"));
    }
}
