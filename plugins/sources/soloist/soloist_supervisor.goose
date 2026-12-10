// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Supervised child process lifecycle, canonical path validation, secret redaction,
// ws.addr/ws.port discovery, and log diagnostics for Spotify Soloist.
namespace kometa_soloist;

import std;
import os;

const SOLOIST_EXIT_EXPIRED_BUILD: i32         = 10;
const SOLOIST_EXPIRED_URL:        const u8[:] = "https://developer.spotify.com/documentation/soloist/reference/downloads-and-updates";
const SOLOIST_ATTRIB_URL:         const u8[:] = "https://open.spotify.com";
const SOLOIST_DATA_SUBDIR:        const u8[:] = "soloist_data";
const SOLOIST_CACHE_SUBDIR:       const u8[:] = "soloist_cache";
const SOLOIST_WS_ADDR_FILE:       const u8[:] = "ws.addr";
const SOLOIST_WS_PORT_FILE:       const u8[:] = "ws.port";
const SOLOIST_DEFAULT_DEV_NAME:   const u8[:] = "Kometa FM";

extern fn native_soloist_is_windows() -> i32 = "soloist_native_is_windows";
extern fn native_soloist_validate_path(
    path:      const u8[:],
    out_canon: u8[:],
) -> i64 = "soloist_native_validate_path";
extern fn native_soloist_spawn(
    exe:         const u8[:],
    device_name: const u8[:],
    api_key:     const u8[:],
    data_dir:    const u8[:],
    cache_dir:   const u8[:],
    ws_bind:     const u8[:],
    out_handle:  u64&,
    out_pid:     u64&,
) -> i32 = "soloist_native_spawn";
extern fn native_soloist_poll_exit(handle: u64, out_code: i32&) -> i32 = "soloist_native_poll_exit";
extern fn native_soloist_read_log(handle: u64, dst: u8[:]) -> i64 = "soloist_native_read_log";
extern fn native_soloist_terminate(handle: u64) = "soloist_native_terminate";

enum SupervisorStatus {
    Stopped,
    Starting,
    Running,
    ExpiredBuild,
    Failed,
}

struct SoloistConfig {
    soloist_path:      u8[..2048] = [],
    api_key:           u8[..512]  = [],
    device_name:       u8[..128]  = [],
    capture_device_id: u8[..256]  = [],
    output_device_id:  u8[..256]  = [],
    data_dir:          u8[..2048] = [],
}

struct SoloistSupervisor {
    handle:        u64              = 0,
    pid:           u64              = 0,
    status:        SupervisorStatus = SupervisorStatus.Stopped,
    exit_code:     i32              = 0,
    ws_addr:       u8[..128]        = [],
    ws_port:       u16              = 0,
    ws_ready:      bool             = false,
    pair_mode:     bool             = false,
    pairing_hint:  bool             = false,
    audio_badge:   u8[..64]         = [],
    last_error:    u8[..256]        = [],
    action_url:    u8[..256]        = [],
    data_sub_dir:  u8[..2048]       = [],
    cache_sub_dir: u8[..2048]       = [],
    log_line_buf:  u8[..4096]       = [],
    started_ns:    i64              = 0,
}

fn utf8_clamp_len(src: const u8[:], max_bytes: i64) -> i64 {
    let n = min(src.len, max_bytes);
    guard n > 0 && n < src.len else { return max(0, n); }
    if (src[n] & 0xC0) != 0x80 { return n; }
    var k = n - 1;
    var steps: i64 = 0;
    while k >= 0 && steps < 3 && (src[k] & 0xC0) == 0x80 {
        k -= 1;
        steps += 1;
    }
    guard k >= 0 else { return n; }
    let b = src[k];
    let seq_len = if (b & 0xE0) == 0xC0 {
        2
    } else if (b & 0xF0) == 0xE0 {
        3
    } else if (b & 0xF8) == 0xF0 {
        4
    } else {
        0
    };
    if seq_len > 0 && k + seq_len > n {
        return k;
    }
    return n;
}

inline fn bounded_set<B>(dst: B&, src: const u8[:]) -> bool {
    guard src.len <= dst.cap else { return false; }
    dst.clear();
    dst.append(src);
    return true;
}

inline fn bounded_set_trunc<B>(dst: B&, src: const u8[:]) {
    dst.clear();
    let n = utf8_clamp_len(src, dst.cap);
    if n > 0 {
        dst.append(src[..n]);
    }
}

fn set_config_fields(
    cfg:               SoloistConfig&,
    soloist_path:      const u8[:],
    api_key:           const u8[:],
    device_name:       const u8[:],
    capture_device_id: const u8[:],
    data_dir:          const u8[:],
    output_device_id:  const u8[:] = "",
) -> bool {
    var ok = true;
    ok = ok && bounded_set(cfg.soloist_path, soloist_path);
    ok = ok && bounded_set(cfg.api_key, api_key);
    ok = ok && bounded_set(cfg.device_name, device_name);
    ok = ok && bounded_set(cfg.capture_device_id, capture_device_id);
    ok = ok && bounded_set(cfg.output_device_id, output_device_id);
    ok = ok && bounded_set(cfg.data_dir, data_dir);
    return ok;
}

inline fn is_windows_host() -> bool {
    return native_soloist_is_windows() != 0;
}

inline fn ascii_lower_byte(c: u8) -> u8 {
    return if c >= 'A' && c <= 'Z' { c + ('a' - 'A') } else { c };
}

fn eq_ascii_ci(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for i in a.len {
        if ascii_lower_byte(a[i]) != ascii_lower_byte(b[i]) {
            return false;
        }
    }
    return true;
}

fn contains_ascii_ci(hay: const u8[:], needle: const u8[:]) -> bool {
    guard needle.len > 0 else { return true; }
    guard hay.len >= needle.len else { return false; }
    let limit = hay.len - needle.len + 1;
    for i in limit {
        var matched = true;
        for j in needle.len {
            if ascii_lower_byte(hay[i + j]) != ascii_lower_byte(needle[j]) {
                matched = false;
                break;
            }
        }
        if matched { return true; }
    }
    return false;
}

fn join_path(base: const u8[:], leaf: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append(base);
    if out.len > 0 && out[out.len - 1] != '/' && out[out.len - 1] != '\\' {
        out.push('/');
    }
    out.append(leaf);
}

fn trim_ascii_ws(s: const u8[:]) -> const u8[:] {
    var start: i64 = 0;
    while start < s.len && (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n') {
        start += 1;
    }
    var end = s.len;
    while end > start && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r' || s[end - 1] == '\n') {
        end -= 1;
    }
    return s[start..end];
}

fn path_basename(path: const u8[:]) -> const u8[:] {
    var last_sep: i64 = -1;
    for b, i in path {
        if b == '/' || b == '\\' {
            last_sep = i;
        }
    }
    if last_sep < 0 { return path; }
    return path[(last_sep + 1)..];
}

// Validates `path` syntax without touching disk: rejects empty/overlong/NUL paths,
// UNC/device prefixes, `..` traversal components, and non-`soloist(.exe)` basenames.
//
// Example:
//   validate_soloist_path_syntax("C:\\tools\\soloist.exe", true, err) -> true
//   validate_soloist_path_syntax("C:\\tools\\..\\soloist.exe", true, err) -> false
fn validate_soloist_path_syntax(path: const u8[:], for_windows: bool, out_err: u8[>..]&) -> bool {
    out_err.clear();
    guard path.len > 0 && path.len < 4096 else {
        out_err.append("soloist_path is empty or too long");
        return false;
    }
    for b in path {
        if b == 0 {
            out_err.append("soloist_path contains NUL byte");
            return false;
        }
    }
    if path.len >= 2 && (path[0] == '\\' || path[0] == '/') && (path[1] == '\\' || path[1] == '/') {
        out_err.append("UNC or network paths are not permitted for soloist_path");
        return false;
    }

    var i: i64 = 0;
    let n = path.len;
    while i < n {
        while i < n && (path[i] == '/' || path[i] == '\\') {
            i += 1;
        }
        let seg_start = i;
        while i < n && path[i] != '/' && path[i] != '\\' {
            i += 1;
        }
        if i - seg_start == 2 && path[seg_start] == '.' && path[seg_start + 1] == '.' {
            out_err.append("path traversal '..' is not permitted in soloist_path");
            return false;
        }
    }

    let base = path_basename(path);
    if for_windows {
        guard eq_ascii_ci(base, "soloist.exe") else {
            out_err.append("soloist_path basename must be soloist.exe on Windows");
            return false;
        }
    } else {
        guard base == "soloist" else {
            out_err.append("soloist_path basename must be soloist on POSIX");
            return false;
        }
    }
    return true;
}

// Validates `path` syntactically and canonically on disk (regular file, !UNC, no `..`,
// canonical basename equal to `soloist.exe` on Windows or `soloist` on POSIX).
//
// Example:
//   validate_soloist_path("C:\\soloist\\soloist.exe", canon, err) -> true/false
fn validate_soloist_path(path: const u8[:], out_canon: u8[>..]&, out_err: u8[>..]&) -> bool {
    out_canon.clear();
    var committed = false;
    defer if !committed { out_canon.clear(); };

    guard validate_soloist_path_syntax(path, is_windows_host(), out_err) else {
        return false;
    }
    var buf: u8[4096] = [0; 4096];
    let n = native_soloist_validate_path(path, buf[..]);
    if n < 0 {
        out_err.clear();
        if n == -2 {
            out_err.append("UNC or traversal path rejected for soloist_path");
        } else if n == -3 {
            out_err.append("soloist_path does not exist or cannot be opened");
        } else if n == -4 {
            out_err.append("soloist_path must refer to a regular file");
        } else if n == -5 {
            out_err.append("canonical soloist_path basename must be soloist.exe / soloist");
        } else {
            out_err.append("invalid soloist_path");
        }
        return false;
    }
    guard n > 0 && n <= buf.len else {
        out_err.append("failed to canonicalize soloist_path");
        return false;
    }
    out_canon.append(buf[..n]);
    committed = true;
    return true;
}

inline fn is_redact_space(c: u8) -> bool {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

inline fn is_flag_boundary_before(s: const u8[:], pos: i64) -> bool {
    if pos == 0 { return true; }
    let c = s[pos - 1];
    let is_id = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
    return !is_id;
}

fn skip_arg_token(s: const u8[:], start: i64) -> i64 {
    let n = s.len;
    var i = start;
    guard i < n else { return i; }
    let q = s[i];
    if q == '"' || q == '\'' {
        i += 1;
        while i < n {
            if s[i] == '\\' && i + 1 < n {
                i += 2;
                continue;
            }
            if s[i] == q {
                i += 1;
                break;
            }
            i += 1;
        }
        return i;
    }
    while i < n && !is_redact_space(s[i]) && s[i] != ';' {
        i += 1;
    }
    return i;
}

// Redacts `-k <key>`, `-k=<key>`, `--api-key <key>`, `--api-key=<key>`, and optional
// literal `known_secret` occurrences from log/error text into `out`.
//
// Example:
//   redact_soloist_secrets("spawn --api-key=secret123 --ws 127.0.0.1:0", out)
//   -> out = "spawn --api-key=[REDACTED] --ws 127.0.0.1:0"
fn redact_soloist_secrets(line: const u8[:], out: u8[>..]&, known_secret: const u8[:] = "") {
    out.clear();
    let n = line.len;
    var i: i64 = 0;
    while i < n {
        if known_secret.len >= 4 && i + known_secret.len <= n && line[i..(i + known_secret.len)] == known_secret {
            out.append("[REDACTED]");
            i += known_secret.len;
            continue;
        }
        if is_flag_boundary_before(line, i) {
            if i + 10 <= n && line[i..(i + 10)] == "--api-key=" {
                out.append("--api-key=[REDACTED]");
                i = skip_arg_token(line, i + 10);
                continue;
            }
            if i + 9 < n && line[i..(i + 9)] == "--api-key" && is_redact_space(line[i + 9]) {
                out.append("--api-key ");
                var j = i + 9;
                while j < n && (line[j] == ' ' || line[j] == '\t') { j += 1; }
                out.append("[REDACTED]");
                i = skip_arg_token(line, j);
                continue;
            }
            if i + 3 <= n && line[i..(i + 3)] == "-k=" {
                out.append("-k=[REDACTED]");
                i = skip_arg_token(line, i + 3);
                continue;
            }
            if i + 2 < n && line[i..(i + 2)] == "-k" && is_redact_space(line[i + 2]) {
                out.append("-k ");
                var j = i + 2;
                while j < n && (line[j] == ' ' || line[j] == '\t') { j += 1; }
                out.append("[REDACTED]");
                i = skip_arg_token(line, j);
                continue;
            }
        }
        out.push(line[i]);
        i += 1;
    }
}

// Extracts an audio codec/lossless quality badge from a Soloist log line when present.
//
// Example:
//   extract_audio_badge_from_log("audio format: lossless FLAC 24-bit 44.1 kHz", badge)
//   -> true, badge = "Lossless FLAC 24-bit/44.1kHz"
fn extract_audio_badge_from_log(line: const u8[:], out_badge: u8[>..]&) -> bool {
    let has_lossless = contains_ascii_ci(line, "lossless");
    let has_flac = contains_ascii_ci(line, "flac");
    let has_24 = contains_ascii_ci(line, "24-bit") || contains_ascii_ci(line, "24bit") || contains_ascii_ci(line, "24 bit");
    let has_16 = contains_ascii_ci(line, "16-bit") || contains_ascii_ci(line, "16bit") || contains_ascii_ci(line, "16 bit");
    let has_44 = contains_ascii_ci(line, "44.1") || contains_ascii_ci(line, "44100");
    let has_48 = contains_ascii_ci(line, "48khz") || contains_ascii_ci(line, "48 khz") || contains_ascii_ci(line, "48000");
    let has_96 = contains_ascii_ci(line, "96khz") || contains_ascii_ci(line, "96 khz") || contains_ascii_ci(line, "96000");
    let has_192 = contains_ascii_ci(line, "192khz") || contains_ascii_ci(line, "192 khz") || contains_ascii_ci(line, "192000");

    if has_lossless || has_flac {
        out_badge.clear();
        out_badge.append(if has_flac { "Lossless FLAC" } else { "Lossless" });
        if has_24 {
            out_badge.append(" 24-bit");
        } else if has_16 {
            out_badge.append(" 16-bit");
        }
        if has_192 {
            out_badge.append("/192kHz");
        } else if has_96 {
            out_badge.append("/96kHz");
        } else if has_48 {
            out_badge.append("/48kHz");
        } else if has_44 {
            out_badge.append("/44.1kHz");
        }
        return true;
    }

    if contains_ascii_ci(line, "vorbis") || contains_ascii_ci(line, "ogg") {
        out_badge.clear();
        if contains_ascii_ci(line, "320") {
            out_badge.append("Ogg Vorbis 320k");
        } else if contains_ascii_ci(line, "160") {
            out_badge.append("Ogg Vorbis 160k");
        } else if contains_ascii_ci(line, "96") {
            out_badge.append("Ogg Vorbis 96k");
        } else {
            out_badge.append("Ogg Vorbis");
        }
        return true;
    }

    if contains_ascii_ci(line, "aac") &&
        (contains_ascii_ci(line, "codec") || contains_ascii_ci(line, "format") || contains_ascii_ci(line, "kbps")) {
        out_badge.clear();
        if contains_ascii_ci(line, "256") {
            out_badge.append("AAC 256k");
        } else if contains_ascii_ci(line, "128") {
            out_badge.append("AAC 128k");
        } else {
            out_badge.append("AAC");
        }
        return true;
    }
    return false;
}

// Parses trimmed `ws.addr` and `ws.port` text payloads; accepts loopback addresses only.
//
// Example:
//   parse_ws_addr_port("127.0.0.1\n", "49152\n", addr, port) -> true, addr="127.0.0.1", port=49152
fn parse_ws_addr_port(
    addr_raw: const u8[:],
    port_raw: const u8[:],
    out_addr: u8[>..]&,
    out_port: u16&,
) -> bool {
    out_addr.clear();
    out_port = 0;
    var committed = false;
    defer if !committed {
        out_addr.clear();
        out_port = 0;
    };

    let addr = trim_ascii_ws(addr_raw);
    let port_txt = trim_ascii_ws(port_raw);
    guard addr.len > 0 && port_txt.len > 0 else { return false; }
    guard addr == "127.0.0.1" || addr == "::1" || eq_ascii_ci(addr, "localhost") else {
        return false;
    }

    var p: u64 = 0;
    for b in port_txt {
        guard b >= '0' && b <= '9' else { return false; }
        p = p * 10 + (b - '0');
        guard p <= 65535 else { return false; }
    }
    guard p > 0 && p <= 65535 else { return false; }

    out_addr.append(addr);
    out_port = p as! u16;
    committed = true;
    return true;
}

fn read_ws_endpoint(sup: SoloistSupervisor&) -> bool {
    guard sup.data_sub_dir.len > 0 else { return false; }
    var addr_path: u8[>..] = [];
    var port_path: u8[>..] = [];
    join_path(sup.data_sub_dir[..], SOLOIST_WS_ADDR_FILE, addr_path);
    join_path(sup.data_sub_dir[..], SOLOIST_WS_PORT_FILE, port_path);

    guard file_exists(addr_path[..]) && file_exists(port_path[..]) else { return false; }
    var addr_raw: u8[>..] = [];
    var port_raw: u8[>..] = [];
    guard read_file(addr_path[..], addr_raw) && read_file(port_path[..], port_raw) else { return false; }

    var addr_clean: u8[>..] = [];
    var port:       u16     = 0;
    guard parse_ws_addr_port(addr_raw[..], port_raw[..], addr_clean, port) else { return false; }
    guard bounded_set(sup.ws_addr, addr_clean[..]) else { return false; }
    sup.ws_port = port;
    sup.ws_ready = true;
    if sup.status == SupervisorStatus.Starting {
        sup.status = SupervisorStatus.Running;
    }
    return true;
}

fn is_running(sup: const SoloistSupervisor&) -> bool {
    return sup.handle != 0 && (sup.status == SupervisorStatus.Starting || sup.status == SupervisorStatus.Running);
}

fn terminate(sup: SoloistSupervisor&) {
    if sup.handle != 0 {
        native_soloist_terminate(sup.handle);
        sup.handle = 0;
    }
    sup.pid = 0;
    sup.ws_ready = false;
    sup.pair_mode = false;
    sup.ws_port = 0;
    sup.ws_addr.clear();
    sup.log_line_buf.clear();
    if sup.status == SupervisorStatus.Starting || sup.status == SupervisorStatus.Running {
        sup.status = SupervisorStatus.Stopped;
    }
}

fn ensure_dir_tree(path: const u8[:]) -> bool {
    guard path.len > 0 else { return false; }
    if is_dir(path) { return true; }
    var cur: u8[>..] = [];
    for b, i in path {
        if (b == '/' || b == '\\') && i > 0 {
            if !(cur.len == 2 && cur[1] == ':') {
                let _ = make_dir(cur[..]);
            }
        }
        cur.push(b);
    }
    return make_dir(path);
}

// Validates `cfg` and spawns `<soloist_path> --device-name ... --api-key ... --data-dir ... --cache-dir ... [--ws 127.0.0.1:0 | --pair]`.
fn spawn(sup: SoloistSupervisor&, cfg: const SoloistConfig&, pair_mode: bool = false) -> bool {
    sup.terminate();
    sup.exit_code = 0;
    sup.pair_mode = pair_mode;
    sup.pairing_hint = pair_mode;
    sup.audio_badge.clear();
    sup.last_error.clear();
    sup.action_url.clear();

    var err:   u8[>..] = [];
    var canon: u8[>..] = [];
    guard validate_soloist_path(cfg.soloist_path[..], canon, err) else {
        sup.status = SupervisorStatus.Failed;
        var red_err: u8[>..] = [];
        redact_soloist_secrets(err[..], red_err, cfg.api_key[..]);
        bounded_set_trunc(sup.last_error, red_err[..]);
        return false;
    }
    guard cfg.api_key.len > 0 else {
        sup.status = SupervisorStatus.Failed;
        bounded_set_trunc(sup.last_error, "api_key is required in Soloist plugin settings");
        return false;
    }
    guard cfg.data_dir.len > 0 else {
        sup.status = SupervisorStatus.Failed;
        bounded_set_trunc(sup.last_error, "plugin data directory is unavailable");
        return false;
    }

    var dsub: u8[>..] = [];
    var csub: u8[>..] = [];
    join_path(cfg.data_dir[..], SOLOIST_DATA_SUBDIR, dsub);
    join_path(cfg.data_dir[..], SOLOIST_CACHE_SUBDIR, csub);
    guard bounded_set(sup.data_sub_dir, dsub[..]) && bounded_set(sup.cache_sub_dir, csub[..]) else {
        sup.status = SupervisorStatus.Failed;
        bounded_set_trunc(sup.last_error, "soloist data/cache path exceeds buffer capacity");
        return false;
    }
    guard ensure_dir_tree(sup.data_sub_dir[..]) && ensure_dir_tree(sup.cache_sub_dir[..]) else {
        sup.status = SupervisorStatus.Failed;
        bounded_set_trunc(sup.last_error, "failed to create soloist data/cache directories");
        return false;
    }

    // Clear stale ws.addr / ws.port from any previous unclean exit.
    var old_addr: u8[>..] = [];
    var old_port: u8[>..] = [];
    join_path(sup.data_sub_dir[..], SOLOIST_WS_ADDR_FILE, old_addr);
    join_path(sup.data_sub_dir[..], SOLOIST_WS_PORT_FILE, old_port);
    let _ = delete_file(old_addr[..]);
    let _ = delete_file(old_port[..]);

    let dev_name = if cfg.device_name.len > 0 { cfg.device_name[..] } else { SOLOIST_DEFAULT_DEV_NAME };
    var h:   u64 = 0;
    var pid: u64 = 0;
    let ws_arg = if pair_mode { "--pair" } else { "127.0.0.1:0" };
    let rc = native_soloist_spawn(
        canon[..],
        dev_name,
        cfg.api_key[..],
        sup.data_sub_dir[..],
        sup.cache_sub_dir[..],
        ws_arg,
        h,
        pid,
    );
    guard rc == 0 && h != 0 else {
        sup.status = SupervisorStatus.Failed;
        bounded_set_trunc(sup.last_error, "failed to spawn Soloist executable");
        return false;
    }

    sup.handle = h;
    sup.pid = pid;
    sup.status = SupervisorStatus.Starting;
    sup.started_ns = clock_ns();
    return true;
}

fn process_log_line(sup: SoloistSupervisor&, raw_line: const u8[:], known_secret: const u8[:]) {
    let trimmed = trim_ascii_ws(raw_line);
    guard trimmed.len > 0 else { return; }

    var clean: u8[>..] = [];
    redact_soloist_secrets(trimmed, clean, known_secret);

    var badge: u8[>..] = [];
    if extract_audio_badge_from_log(clean[..], badge) {
        bounded_set_trunc(sup.audio_badge, badge[..]);
    }
    if contains_ascii_ci(clean[..], "not logged in") ||
        contains_ascii_ci(clean[..], "zeroconf") ||
        contains_ascii_ci(clean[..], "unpaired") ||
        contains_ascii_ci(clean[..], "not paired") ||
        contains_ascii_ci(clean[..], "--pair") ||
        contains_ascii_ci(clean[..], "waiting for connection") {
        sup.pairing_hint = true;
    } else if contains_ascii_ci(clean[..], "authenticated") ||
        contains_ascii_ci(clean[..], "logged in") ||
        contains_ascii_ci(clean[..], "paired") {
        sup.pairing_hint = false;
    }
    if contains_ascii_ci(clean[..], "error") || contains_ascii_ci(clean[..], "fatal") ||
        contains_ascii_ci(clean[..], "failed") {
        bounded_set_trunc(sup.last_error, clean[..]);
    }
}

// Non-blocking drain of child stdout/stderr log pipe; updates `audio_badge` and `pairing_hint`.
fn poll_logs(sup: SoloistSupervisor&, known_secret: const u8[:] = "") {
    guard sup.handle != 0 else { return; }
    var chunk: u8[2048] = [0; 2048];
    for _ in 8 {
        let n = native_soloist_read_log(sup.handle, chunk[..]);
        if n <= 0 { break; }
        let got = min(n, chunk.len);
        for i in got {
            let b = chunk[i];
            if b == '\n' {
                sup.process_log_line(sup.log_line_buf[..], known_secret);
                sup.log_line_buf.clear();
            } else if b != '\r' {
                if sup.log_line_buf.len >= sup.log_line_buf.cap {
                    sup.process_log_line(sup.log_line_buf[..], known_secret);
                    sup.log_line_buf.clear();
                }
                sup.log_line_buf.push(b);
            }
        }
    }
}

// Formats actionable diagnostic message and `action_url` for a child exit code.
fn diagnose_exit_code(
    code:         i32,
    out_code_str: u8[>..]&,
    out_msg:      u8[>..]&,
    out_url:      u8[>..]&,
    pairing_hint: bool = false,
) {
    out_code_str.clear();
    out_msg.clear();
    out_url.clear();
    if code == SOLOIST_EXIT_EXPIRED_BUILD {
        out_code_str.append("expired_build");
        out_msg.append("Spotify Soloist build expired (exit code 10, 90-day limit). Please download a newer Soloist build.");
        out_url.append(SOLOIST_EXPIRED_URL);
        return;
    }
    if pairing_hint {
        out_code_str.append("pairing_required");
        format(
            out_msg,
            "Spotify Soloist exited (code ",
            code,
            ") before Connect pairing completed. Select the device in the Spotify app or run --pair.",
        );
        return;
    }
    out_code_str.append("child_exited");
    format(out_msg, "Spotify Soloist exited unexpectedly with code ", code, ".");
}

// Non-blocking check for child process exit; returns `true` once exited and populates diagnostics.
fn poll_exit(sup: SoloistSupervisor&, known_secret: const u8[:] = "") -> bool {
    guard sup.handle != 0 else { return false; }
    var code: i32 = 0;
    let st = native_soloist_poll_exit(sup.handle, code);
    guard st == 1 else { return false; }

    sup.poll_logs(known_secret);
    if sup.log_line_buf.len > 0 {
        sup.process_log_line(sup.log_line_buf[..], known_secret);
        sup.log_line_buf.clear();
    }

    let was_pair_mode = sup.pair_mode;
    sup.exit_code = code;
    sup.ws_ready = false;
    sup.pair_mode = false;
    sup.ws_port = 0;
    sup.ws_addr.clear();
    native_soloist_terminate(sup.handle);
    sup.handle = 0;
    sup.pid = 0;

    if was_pair_mode && code == 0 {
        sup.pairing_hint = false;
        sup.last_error.clear();
        sup.action_url.clear();
        sup.status = SupervisorStatus.Stopped;
        return true;
    }

    var err_code: u8[>..] = [];
    var err_msg:  u8[>..] = [];
    var err_url:  u8[>..] = [];
    diagnose_exit_code(code, err_code, err_msg, err_url, sup.pairing_hint);
    if code != SOLOIST_EXIT_EXPIRED_BUILD && sup.last_error.len > 0 {
        err_msg.append(" ");
        err_msg.append(sup.last_error[..]);
    }
    sup.status = if code == SOLOIST_EXIT_EXPIRED_BUILD {
        SupervisorStatus.ExpiredBuild
    } else {
        SupervisorStatus.Failed
    };
    bounded_set_trunc(sup.last_error, err_msg[..]);
    bounded_set_trunc(sup.action_url, err_url[..]);
    return true;
}
