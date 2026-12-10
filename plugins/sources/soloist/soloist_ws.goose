// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// WebSocket protocol bridge (`kometa_source_v1` <-> Spotify Soloist local WS),
// JSON translators, declarative `UiNode` builder, and bounded-timeout WS pump loop.
namespace kometa_soloist;

import std;
import os;
import json;
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace net = wing_net;
namespace rfc = wing_rfc;
namespace rt = wing_realtime;
namespace wcli = wing_client;

const SOLOIST_PLUGIN_ID:  const u8[:] = "soloist";
const SOLOIST_PLUGIN_ABI: const u8[:] = "kometa_source_v1";

const SOLOIST_STATUS_STOPPED:   u8 = 0;
const SOLOIST_STATUS_PLAYING:   u8 = 1;
const SOLOIST_STATUS_PAUSED:    u8 = 2;
const SOLOIST_STATUS_BUFFERING: u8 = 3;

const SOLOIST_REPEAT_OFF:     u8 = 0;
const SOLOIST_REPEAT_CONTEXT: u8 = 1;
const SOLOIST_REPEAT_TRACK:   u8 = 2;

const SOLOIST_ACT_PLAY:    u16 = 1;
const SOLOIST_ACT_PAUSE:   u16 = 2;
const SOLOIST_ACT_NEXT:    u16 = 4;
const SOLOIST_ACT_PREV:    u16 = 8;
const SOLOIST_ACT_SEEK:    u16 = 16;
const SOLOIST_ACT_VOLUME:  u16 = 32;
const SOLOIST_ACT_SHUFFLE: u16 = 64;
const SOLOIST_ACT_REPEAT:  u16 = 128;
const SOLOIST_ACT_QUEUE:   u16 = 256;
const SOLOIST_ACT_TOGGLE:  u16 = 512;
const SOLOIST_ACT_ALL:     u16 = 1023;

const SOLOIST_QUEUE_PREV_CAP:     i64 = 10;
const SOLOIST_QUEUE_UPCOMING_CAP: i64 = 50;

const SOLOIST_QUEUE_SRC_CONTEXT:  u8 = 0;
const SOLOIST_QUEUE_SRC_QUEUE:    u8 = 1;
const SOLOIST_QUEUE_SRC_AUTOPLAY: u8 = 2;

const SOLOIST_WS_POLL_MS:            i32 = 25;
const SOLOIST_WS_CONNECT_TIMEOUT_MS: i32 = 1500;
const SOLOIST_RESPAWN_BACKOFF_NS:    i64 = 2000000000;

struct SoloistQueueItem {
    uri:         u8[160] = [0; 160],
    uri_len:     u8      = 0,
    title:       u8[96]  = [0; 96],
    title_len:   u8      = 0,
    artist:      u8[64]  = [0; 64],
    artist_len:  u8      = 0,
    album:       u8[64]  = [0; 64],
    album_len:   u8      = 0,
    duration_ms: u64     = 0,
    source:      u8      = 0,
}

struct SoloistOutFrame {
    buf: u8[512] = [0; 512],
    len: u16     = 0,
}

struct SoloistCmdBatch {
    frames: SoloistOutFrame[2] = [SoloistOutFrame { .. }; 2],
    count:  i64                = 0,
}

struct SoloistPluginState {
    cfg:                SoloistConfig        = SoloistConfig { .. },
    sup:                SoloistSupervisor    = SoloistSupervisor { .. },
    env_data_dir:       u8[..2048]           = [],
    configured:         bool                 = false,
    connected_host:     bool                 = false,
    connected_soloist:  bool                 = false,
    logged_in:          bool                 = false,
    is_active:          bool                 = false,
    pairing_required:   bool                 = false,
    expired_build:      bool                 = false,
    shutdown_requested: bool                 = false,
    shutdown_reason:    u8[..128]            = [],
    status:             u8                   = 0,
    device_name:        u8[..128]            = [],
    title:              u8[..256]            = [],
    artist:             u8[..128]            = [],
    album:              u8[..128]            = [],
    track_uri:          u8[..256]            = [],
    external_url:       u8[..256]            = [],
    cover_url:          u8[..256]            = [],
    duration_ms:        u64                  = 0,
    position_ms:        u64                  = 0,
    timestamp_ms:       u64                  = 0,
    speed:              f32                  = 1.0,
    volume:             u8                   = 100,
    shuffle:            bool                 = false,
    repeat:             u8                   = 0,
    available_actions:  u16                  = 0,
    notice:             u8[..256]            = [],
    error_code:         u8[..64]             = [],
    error_message:      u8[..256]            = [],
    error_url:          u8[..256]            = [],
    ui_revision:        u64                  = 0,
    hello_dirty:        bool                 = true,
    ui_dirty:           bool                 = true,
    state_dirty:        bool                 = false,
    queue_dirty:        bool                 = false,
    error_dirty:        bool                 = false,
    respawn_needed:     bool                 = false,
    pending_pair:       bool                 = false,
    next_spawn_ns:      i64                  = 0,
    prev_queue:         SoloistQueueItem[10] = [SoloistQueueItem { .. }; 10],
    prev_count:         i64                  = 0,
    upcoming_queue:     SoloistQueueItem[50] = [SoloistQueueItem { .. }; 50],
    upcoming_count:     i64                  = 0,
}

fn fixed_set8(dst: u8[:], out_len: u8&, src: const u8[:]) {
    let n = utf8_clamp_len(src, min(dst.len, 255));
    for i in n {
        dst[i] = src[i];
    }
    out_len = n as! u8;
}

inline fn fixed_text8(buf: const u8[:], len: u8) -> const u8[:] {
    let n = clamp(len as i64, 0, buf.len);
    return buf[..n];
}

inline fn out_frame_slice(f: const SoloistOutFrame&) -> const u8[:] {
    let n = clamp(f.len as i64, 0, f.buf.len);
    return f.buf[..n];
}

fn batch_push(batch: SoloistCmdBatch&, msg: const u8[:]) -> bool {
    guard batch.count >= 0 && batch.count < 2 else { return false; }
    guard msg.len > 0 && msg.len <= 512 else { return false; }
    let idx = batch.count;
    for i in msg.len {
        batch.frames[idx].buf[i] = msg[i];
    }
    batch.frames[idx].len = msg.len as! u16;
    batch.count += 1;
    return true;
}

fn is_safe_https_url(s: const u8[:]) -> bool {
    guard s.len > 8 && starts_with(s, "https://") else { return false; }
    let first = s[8];
    if first == '/' || first == '.' || first == ':' { return false; }
    for b in s {
        if b <= 0x20 || b == 0x7F || b == '"' || b == '<' || b == '>' {
            return false;
        }
    }
    return true;
}

// Parses a loopback WebSocket URL (`ws://127.0.0.1:<port>/path`, `localhost`, or `[::1]`).
//
// Example:
//   parse_ws_url("ws://127.0.0.1:48000/ws/plugin", host, port, path)
//   -> true, host="127.0.0.1", port=48000, path="/ws/plugin"
fn parse_ws_url(
    url:      const u8[:],
    out_host: u8[>..]&,
    out_port: u16&,
    out_path: u8[>..]&,
) -> bool {
    out_host.clear();
    out_port = 0;
    out_path.clear();
    var committed = false;
    defer if !committed {
        out_host.clear();
        out_port = 0;
        out_path.clear();
    };

    let s = trim_ascii_ws(url);
    guard s.len > 7 && starts_with(s, "ws://") else { return false; }
    let rest = s[5..];

    var host_slice = rest[..0];
    var after_host = rest;
    if rest.len > 0 && rest[0] == '[' {
        let close = find(rest, "]");
        guard close > 1 else { return false; }
        host_slice = rest[1..close];
        after_host = rest[(close + 1)..];
    } else {
        var sep = rest.len;
        for b, i in rest {
            if b == ':' || b == '/' {
                sep = i;
                break;
            }
        }
        host_slice = rest[..sep];
        after_host = rest[sep..];
    }

    guard host_slice == "127.0.0.1" || host_slice == "::1" || eq_ascii_ci(host_slice, "localhost") else {
        return false;
    }

    guard after_host.len >= 2 && after_host[0] == ':' else { return false; }
    let port_and_path = after_host[1..];
    var slash_idx = port_and_path.len;
    for b, i in port_and_path {
        if b == '/' {
            slash_idx = i;
            break;
        }
    }
    let port_txt = port_and_path[..slash_idx];
    guard port_txt.len > 0 else { return false; }
    var port_val: u64 = 0;
    for b in port_txt {
        guard b >= '0' && b <= '9' else { return false; }
        port_val = port_val * 10 + (b - '0');
        guard port_val <= 65535 else { return false; }
    }
    guard port_val > 0 && port_val <= 65535 else { return false; }

    let path_slice = if slash_idx < port_and_path.len {
        port_and_path[slash_idx..]
    } else {
        "/ws/plugin"
    };
    for b in path_slice {
        guard b > 0x20 && b != 0x7F else { return false; }
    }

    out_host.append(host_slice);
    out_port = port_val as! u16;
    out_path.append(path_slice);
    committed = true;
    return true;
}

fn build_hub_ws_url(port: u16, out: u8[>..]&) -> bool {
    out.clear();
    guard port > 0 else { return false; }
    format(out, "ws://127.0.0.1:", port, "/ws/plugin");
    return true;
}

fn route_hint(st: const SoloistPluginState&) -> const u8[:] {
    if st.cfg.capture_device_id.len > 0 { return "virtual_cable"; }
    if is_windows_host() { return "process_loopback"; }
    return "control_only";
}

fn route_label(st: const SoloistPluginState&) -> const u8[:] {
    if st.cfg.capture_device_id.len > 0 { return "Virtual Cable"; }
    if is_windows_host() { return "Process Loopback (Visualizer Only)"; }
    return "Control Only";
}

fn status_name(st_code: u8) -> const u8[:] {
    if st_code == SOLOIST_STATUS_PLAYING { return "playing"; }
    if st_code == SOLOIST_STATUS_PAUSED { return "paused"; }
    if st_code == SOLOIST_STATUS_BUFFERING { return "buffering"; }
    return "stopped";
}

fn repeat_name(rp_code: u8) -> const u8[:] {
    if rp_code == SOLOIST_REPEAT_CONTEXT { return "context"; }
    if rp_code == SOLOIST_REPEAT_TRACK { return "track"; }
    return "off";
}

fn queue_src_name(src: u8) -> const u8[:] {
    if src == SOLOIST_QUEUE_SRC_QUEUE { return "queue"; }
    if src == SOLOIST_QUEUE_SRC_AUTOPLAY { return "autoplay"; }
    return "context";
}

inline fn ws_kv_str(out: u8[>..]&, comma: bool, key: const u8[:], val: const u8[:]) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_string(out, val);
}

inline fn ws_kv_bool(out: u8[>..]&, comma: bool, key: const u8[:], val: bool) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_bool(out, val);
}

inline fn ws_kv_int(out: u8[>..]&, comma: bool, key: const u8[:], val: i64) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_int(out, val);
}

inline fn ws_kv_num(out: u8[>..]&, comma: bool, key: const u8[:], val: f64) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_number(out, val);
}

fn compute_available_actions(st: const SoloistPluginState&) -> u16 {
    if !st.connected_soloist || !st.logged_in || st.expired_build {
        return 0;
    }
    if st.available_actions != 0 {
        return st.available_actions;
    }
    return SOLOIST_ACT_ALL;
}

// Serializes the `plugin_hello` handshake frame for `/ws/plugin`.
fn encode_plugin_hello(st: const SoloistPluginState&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    ws_kv_str(out, false, "type", "plugin_hello");
    ws_kv_str(out, true, "id", SOLOIST_PLUGIN_ID);
    ws_kv_str(out, true, "abi", SOLOIST_PLUGIN_ABI);
    ws_kv_int(out, true, "target_pid", st.sup.pid as! i64);
    ws_kv_str(out, true, "audio_route_hint", st.route_hint());
    ws_kv_str(out, true, "capture_device_id", st.cfg.capture_device_id[..]);
    ws_kv_str(out, true, "audio_badge", st.sup.audio_badge[..]);
    out.append(",\"capabilities\":[\"play\",\"pause\",\"next\",\"prev\",\"seek\",\"volume\",\"shuffle\",\"repeat\",\"queue\",\"toggle\",\"plugin_ui\"]");
    out.append(",\"policy\":{\"allow_dvr\":false,\"allow_record\":false,\"allow_restream\":false,\"allow_crossfade\":false,\"require_attribution\":true}");
    ws_kv_bool(out, true, "policy_no_dvr", true);
    ws_kv_bool(out, true, "policy_no_record", true);
    ws_kv_bool(out, true, "policy_no_restream", true);
    ws_kv_bool(out, true, "policy_no_crossfade", true);
    out.push('}');
    return true;
}

// Serializes the `plugin_state` frame (`kometa_source_v1`) into `out`.
fn encode_plugin_state(st: const SoloistPluginState&, out: u8[>..]&) -> bool {
    out.clear();
    let dev = if st.device_name.len > 0 {
        st.device_name[..]
    } else if st.cfg.device_name.len > 0 {
        st.cfg.device_name[..]
    } else {
        SOLOIST_DEFAULT_DEV_NAME
    };
    let eff_status = if st.connected_soloist { st.status } else { SOLOIST_STATUS_STOPPED };
    let acts = st.compute_available_actions();

    out.push('{');
    ws_kv_str(out, false, "type", "plugin_state");
    ws_kv_str(out, true, "id", SOLOIST_PLUGIN_ID);
    ws_kv_bool(out, true, "connected", st.connected_soloist);
    ws_kv_bool(out, true, "logged_in", st.logged_in);
    ws_kv_bool(out, true, "is_active", st.is_active);
    ws_kv_bool(out, true, "pairing_hint", st.pairing_required || st.sup.pairing_hint);
    ws_kv_str(out, true, "device_name", dev);
    ws_kv_str(out, true, "status", status_name(eff_status));
    ws_kv_str(out, true, "title", st.title[..]);
    ws_kv_str(out, true, "artist", st.artist[..]);
    ws_kv_str(out, true, "album", st.album[..]);
    ws_kv_str(out, true, "track_uri", st.track_uri[..]);
    ws_kv_str(out, true, "external_url", st.external_url[..]);
    ws_kv_str(out, true, "cover_url", st.cover_url[..]);
    ws_kv_int(out, true, "duration_ms", st.duration_ms as! i64);
    ws_kv_int(out, true, "position_ms", st.position_ms as! i64);
    ws_kv_int(out, true, "timestamp_ms", st.timestamp_ms as! i64);
    ws_kv_num(out, true, "speed", st.speed);
    ws_kv_int(out, true, "volume", st.volume);
    ws_kv_bool(out, true, "shuffle", st.shuffle);
    ws_kv_str(out, true, "repeat", repeat_name(st.repeat));
    ws_kv_int(out, true, "available_actions", acts);
    ws_kv_str(out, true, "audio_badge", st.sup.audio_badge[..]);
    ws_kv_str(out, true, "notice", st.notice[..]);
    out.push('}');
    return true;
}

fn write_queue_entry_json(item: const SoloistQueueItem&, out: u8[>..]&) {
    out.push('{');
    ws_kv_str(out, false, "uri", fixed_text8(item.uri[..], item.uri_len));
    ws_kv_str(out, true, "title", fixed_text8(item.title[..], item.title_len));
    ws_kv_str(out, true, "artist", fixed_text8(item.artist[..], item.artist_len));
    ws_kv_str(out, true, "album", fixed_text8(item.album[..], item.album_len));
    ws_kv_int(out, true, "duration_ms", item.duration_ms as! i64);
    ws_kv_str(out, true, "source", queue_src_name(item.source));
    out.push('}');
}

// Serializes the `plugin_queue` snapshot (`kometa_source_v1`) into `out`.
fn encode_plugin_queue(st: const SoloistPluginState&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    ws_kv_str(out, false, "type", "plugin_queue");
    ws_kv_str(out, true, "id", SOLOIST_PLUGIN_ID);
    out.append(",\"previous\":[");
    let np = clamp(st.prev_count, 0, SOLOIST_QUEUE_PREV_CAP);
    for i in np {
        if i > 0 { out.push(','); }
        write_queue_entry_json(st.prev_queue[i], out);
    }
    out.append("],\"upcoming\":[");
    let nu = clamp(st.upcoming_count, 0, SOLOIST_QUEUE_UPCOMING_CAP);
    for i in nu {
        if i > 0 { out.push(','); }
        write_queue_entry_json(st.upcoming_queue[i], out);
    }
    out.append("]}");
    return true;
}

// Serializes a secret-redacted `plugin_error` frame (`kometa_source_v1`) into `out`.
fn encode_plugin_error(
    code:         const u8[:],
    message:      const u8[:],
    action_url:   const u8[:],
    known_secret: const u8[:],
    out:          u8[>..]&,
) -> bool {
    out.clear();
    var red_msg: u8[>..] = [];
    redact_soloist_secrets(message, red_msg, known_secret);
    let safe_url = if is_safe_https_url(action_url) { action_url } else { "" };

    out.push('{');
    ws_kv_str(out, false, "type", "plugin_error");
    ws_kv_str(out, true, "id", SOLOIST_PLUGIN_ID);
    ws_kv_str(out, true, "code", code);
    ws_kv_str(out, true, "message", red_msg[..]);
    ws_kv_str(out, true, "action_url", safe_url);
    out.push('}');
    return true;
}

fn ui_kv_node(out: u8[>..]&, comma: bool, id: const u8[:], label: const u8[:], value: const u8[:], variant: const u8[:] = "default") {
    if comma { out.push(','); }
    out.push('{');
    ws_kv_str(out, false, "kind", "kv");
    ws_kv_str(out, true, "id", id);
    ws_kv_str(out, true, "label", label);
    ws_kv_str(out, true, "value", value);
    if variant != "default" { ws_kv_str(out, true, "variant", variant); }
    out.push('}');
}

fn ui_button_node(
    out:      u8[>..]&,
    comma:    bool,
    id:       const u8[:],
    label:    const u8[:],
    action:   const u8[:],
    variant:  const u8[:] = "default",
    disabled: bool        = false,
) {
    if comma { out.push(','); }
    out.push('{');
    ws_kv_str(out, false, "kind", "button");
    ws_kv_str(out, true, "id", id);
    ws_kv_str(out, true, "label", label);
    ws_kv_str(out, true, "action", action);
    if variant != "default" { ws_kv_str(out, true, "variant", variant); }
    if disabled { ws_kv_bool(out, true, "disabled", true); }
    out.push('}');
}

// Serializes the declarative `plugin_ui` tree (`UiNode` schema) for setup, pairing, expiry, or connected states.
fn encode_plugin_ui(st: const SoloistPluginState&, out: u8[>..]&) -> bool {
    out.clear();
    let dev = if st.device_name.len > 0 {
        st.device_name[..]
    } else if st.cfg.device_name.len > 0 {
        st.cfg.device_name[..]
    } else {
        SOLOIST_DEFAULT_DEV_NAME
    };
    let badge = if st.sup.audio_badge.len > 0 { st.sup.audio_badge[..] } else { "Standard" };

    var win_var:   const u8[:] = "accent";
    var state_txt: const u8[:] = "Connecting...";
    var state_var: const u8[:] = "default";
    if st.expired_build {
        win_var = "danger";
        state_txt = "Expired Build (Exit 10)";
        state_var = "danger";
    } else if !st.configured {
        win_var = "warn";
        state_txt = "Setup Required";
        state_var = "warn";
    } else if st.pairing_required || st.sup.pairing_hint || (st.connected_soloist && !st.logged_in) {
        win_var = "warn";
        state_txt = "Pairing Required";
        state_var = "warn";
    } else if st.connected_soloist && st.logged_in {
        win_var = "ok";
        state_txt = if st.status == SOLOIST_STATUS_PLAYING {
            "Connected (Playing)"
        } else if st.status == SOLOIST_STATUS_PAUSED {
            "Connected (Paused)"
        } else {
            "Connected (Ready)"
        };
        state_var = "ok";
    } else if st.error_message.len > 0 {
        win_var = "danger";
        state_txt = "Disconnected";
        state_var = "danger";
    }

    out.push('{');
    ws_kv_str(out, false, "type", "plugin_ui");
    ws_kv_str(out, true, "id", SOLOIST_PLUGIN_ID);
    ws_kv_int(out, true, "revision", st.ui_revision as! i64);
    out.append(",\"root\":{\"kind\":\"window\",\"id\":\"soloist_win\",\"label\":\"Spotify Connect (Soloist)\",\"variant\":");
    json::format_string(out, win_var);
    out.append(",\"children\":[{\"kind\":\"col\",\"id\":\"soloist_col\",\"children\":[");

    ui_kv_node(out, false, "kv_status", "Status", state_txt, state_var);
    ui_kv_node(out, true, "kv_device", "Device", dev);
    ui_kv_node(out, true, "kv_route", "Audio Route", st.route_label());
    ui_kv_node(out, true, "kv_quality", "Stream Quality", badge);
    ui_kv_node(out, true, "kv_attrib", "Attribution", "Spotify (open.spotify.com)");

    out.append(",{\"kind\":\"divider\",\"id\":\"div_1\"}");

    if st.expired_build {
        out.append(",{\"kind\":\"text\",\"id\":\"msg_expired\",\"variant\":\"danger\",\"label\":\"Soloist build expired (exit code 10, 90-day limit). Update the external Soloist binary.\"}");
        ui_kv_node(out, true, "kv_update_url", "Download URL", SOLOIST_EXPIRED_URL, "accent");
        out.append(",{\"kind\":\"row\",\"id\":\"act_row\",\"children\":[");
        ui_button_node(out, false, "reconnect", "Retry Launch", "reconnect", "accent");
        out.append("]}");
    } else if !st.configured {
        out.append(",{\"kind\":\"text\",\"id\":\"msg_setup\",\"variant\":\"warn\",\"label\":\"Set soloist_path and api_key in Source Settings (not bundled with Kometa FM).\"}");
        if st.error_message.len > 0 {
            out.append(",{\"kind\":\"text\",\"id\":\"msg_err\",\"variant\":\"danger\",\"label\":");
            json::format_string(out, st.error_message[..]);
            out.push('}');
        }
        out.append(",{\"kind\":\"row\",\"id\":\"act_row\",\"children\":[");
        ui_button_node(out, false, "reconnect", "Reconnect", "reconnect", "default", true);
        out.append("]}");
    } else if st.pairing_required || st.sup.pairing_hint || (st.connected_soloist && !st.logged_in) {
        out.append(",{\"kind\":\"text\",\"id\":\"msg_pair\",\"variant\":\"warn\",\"label\":\"Select your Connect speaker in the Spotify app or click Pair Device.\"}");
        if st.error_message.len > 0 {
            out.append(",{\"kind\":\"text\",\"id\":\"msg_err\",\"variant\":\"danger\",\"label\":");
            json::format_string(out, st.error_message[..]);
            out.push('}');
        }
        out.append(",{\"kind\":\"row\",\"id\":\"act_row\",\"children\":[");
        ui_button_node(out, false, "pair", "Pair Device", "pair", "accent");
        ui_button_node(out, true, "reconnect", "Reconnect", "reconnect");
        out.append("]}");
    } else {
        if st.title.len > 0 {
            ui_kv_node(out, true, "kv_track", "Now Playing", st.title[..], "accent");
        }
        if st.error_message.len > 0 {
            out.append(",{\"kind\":\"text\",\"id\":\"msg_err\",\"variant\":\"danger\",\"label\":");
            json::format_string(out, st.error_message[..]);
            out.push('}');
        }
        out.append(",{\"kind\":\"row\",\"id\":\"act_row\",\"children\":[");
        if st.is_active {
            ui_button_node(out, false, "deactivate", "Pause Connect", "deactivate");
        } else {
            ui_button_node(out, false, "activate", "Activate Connect", "activate", "accent");
        }
        ui_button_node(out, true, "pair", "Pair Device", "pair");
        ui_button_node(out, true, "unpair", "Unpair", "unpair", "warn");
        ui_button_node(out, true, "reconnect", "Reconnect", "reconnect");
        out.append("]}");
    }

    out.append("]}]}");
    out.push('}');
    return true;
}

inline fn mark_ui_dirty(st: SoloistPluginState&) {
    st.ui_revision += 1;
    st.ui_dirty = true;
}

fn set_plugin_error(st: SoloistPluginState&, code: const u8[:], msg: const u8[:], url: const u8[:] = "") {
    bounded_set_trunc(st.error_code, code);
    var red: u8[>..] = [];
    redact_soloist_secrets(msg, red, st.cfg.api_key[..]);
    bounded_set_trunc(st.error_message, red[..]);
    if is_safe_https_url(url) {
        bounded_set_trunc(st.error_url, url);
    } else {
        st.error_url.clear();
    }
    st.error_dirty = true;
    st.mark_ui_dirty();
}

fn clear_plugin_error(st: SoloistPluginState&) {
    if st.error_code.len > 0 || st.error_message.len > 0 || st.error_url.len > 0 {
        st.error_code.clear();
        st.error_message.clear();
        st.error_url.clear();
        st.mark_ui_dirty();
    }
}

fn recompute_configured(st: SoloistPluginState&) {
    if st.cfg.data_dir.len == 0 && st.env_data_dir.len > 0 {
        bounded_set_trunc(st.cfg.data_dir, st.env_data_dir[..]);
    }
    st.configured = (st.cfg.soloist_path.len > 0 && st.cfg.api_key.len > 0 && st.cfg.data_dir.len > 0);
}

fn soloist_cmd_simple(batch: SoloistCmdBatch&, cmd_name: const u8[:]) -> bool {
    var msg: u8[>..] = [];
    msg.append("{\"type\":\"command\",\"command\":");
    json::format_string(msg, cmd_name);
    msg.push('}');
    return batch_push(batch, msg[..]);
}

fn soloist_cmd_play(batch: SoloistCmdBatch&, uri: const u8[:]) -> bool {
    if uri.len == 0 {
        return soloist_cmd_simple(batch, "play");
    }
    var msg: u8[>..] = [];
    msg.append("{\"type\":\"command\",\"command\":\"play\",\"uri\":");
    json::format_string(msg, uri);
    msg.push('}');
    return batch_push(batch, msg[..]);
}

fn soloist_cmd_seek(batch: SoloistCmdBatch&, position_ms: u64) -> bool {
    var msg: u8[>..] = [];
    msg.append("{\"type\":\"command\",\"command\":\"seek\",\"position_ms\":");
    json::format_int(msg, position_ms as! i64);
    msg.push('}');
    return batch_push(batch, msg[..]);
}

fn soloist_cmd_volume(batch: SoloistCmdBatch&, volume: u8) -> bool {
    var msg: u8[>..] = [];
    msg.append("{\"type\":\"command\",\"command\":\"set_volume\",\"volume\":");
    json::format_int(msg, clamp(volume as i64, 0, 100));
    msg.push('}');
    return batch_push(batch, msg[..]);
}

fn soloist_cmd_bool(batch: SoloistCmdBatch&, cmd_name: const u8[:], enabled: bool) -> bool {
    var msg: u8[>..] = [];
    msg.append("{\"type\":\"command\",\"command\":");
    json::format_string(msg, cmd_name);
    msg.append(",\"enabled\":");
    json::format_bool(msg, enabled);
    msg.push('}');
    return batch_push(batch, msg[..]);
}

fn soloist_cmd_repeat(batch: SoloistCmdBatch&, mode: u8) -> bool {
    if mode == SOLOIST_REPEAT_CONTEXT {
        return soloist_cmd_bool(batch, "set_repeat_track", false) &&
            soloist_cmd_bool(batch, "set_repeat_context", true);
    }
    if mode == SOLOIST_REPEAT_TRACK {
        return soloist_cmd_bool(batch, "set_repeat_context", false) &&
            soloist_cmd_bool(batch, "set_repeat_track", true);
    }
    return soloist_cmd_bool(batch, "set_repeat_context", false) &&
        soloist_cmd_bool(batch, "set_repeat_track", false);
}

fn parse_repeat_str(s: const u8[:]) -> u8, bool {
    if s == "off" || s == "none" { return SOLOIST_REPEAT_OFF, true; }
    if s == "context" || s == "all" { return SOLOIST_REPEAT_CONTEXT, true; }
    if s == "track" || s == "one" { return SOLOIST_REPEAT_TRACK, true; }
    return SOLOIST_REPEAT_OFF, false;
}

// Parses a `/ws/plugin` `"host_config"` JSON frame, updating `cfg`/`env_data_dir` without logging secrets.
fn apply_host_config(st: SoloistPluginState&, raw: const u8[:]) -> bool {
    var prev_path: u8[>..] = [];
    var prev_key:  u8[>..] = [];
    var prev_dev:  u8[>..] = [];
    var prev_dir:  u8[>..] = [];
    var prev_cap:  u8[>..] = [];
    prev_path.append(st.cfg.soloist_path[..]);
    prev_key.append(st.cfg.api_key[..]);
    prev_dev.append(st.cfg.device_name[..]);
    prev_dir.append(st.cfg.data_dir[..]);
    prev_cap.append(st.cfg.capture_device_id[..]);

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    var id_ok = true;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::peek(r) == '"' && json::read_string(r, scratch) == "host_config");
        } else if key == "id" && json::peek(r) == '"' {
            let pid = json::read_string(r, scratch);
            id_ok = (pid.len == 0 || pid == SOLOIST_PLUGIN_ID);
        } else if key == "data_dir" && json::peek(r) == '"' {
            let d = json::read_string(r, scratch);
            if d.len > 0 {
                bounded_set_trunc(st.env_data_dir, d);
                bounded_set_trunc(st.cfg.data_dir, d);
            }
        } else if key == "output_device_id" && json::peek(r) == '"' {
            bounded_set_trunc(st.cfg.output_device_id, json::read_string(r, scratch));
        } else if key == "settings" && json::peek(r) == '{' {
            json::each_member(r) { skey =>
                if json::peek(r) == '"' {
                    let v = json::read_string(r, scratch);
                    if skey == "soloist_path" { bounded_set_trunc(st.cfg.soloist_path, v); }
                    else if skey == "api_key" { bounded_set_trunc(st.cfg.api_key, v); }
                    else if skey == "device_name" { bounded_set_trunc(st.cfg.device_name, v); }
                    else if skey == "capture_device_id" { bounded_set_trunc(st.cfg.capture_device_id, v); }
                    else if skey == "output_device_id" { bounded_set_trunc(st.cfg.output_device_id, v); }
                    else if skey == "data_dir" && v.len > 0 {
                        bounded_set_trunc(st.env_data_dir, v);
                        bounded_set_trunc(st.cfg.data_dir, v);
                    }
                } else {
                    json::skip(r);
                }
            };
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok && id_ok else { return false; }

    st.recompute_configured();
    let restart_changed = prev_path[..] != st.cfg.soloist_path[..] ||
        prev_key[..] != st.cfg.api_key[..] ||
        prev_dev[..] != st.cfg.device_name[..] ||
        prev_dir[..] != st.cfg.data_dir[..];
    if restart_changed {
        st.respawn_needed = true;
        st.expired_build = false;
        st.next_spawn_ns = 0;
        if st.configured {
            st.clear_plugin_error();
        }
    }
    if prev_cap[..] != st.cfg.capture_device_id[..] {
        st.hello_dirty = true;
    }
    st.state_dirty = true;
    st.mark_ui_dirty();
    return true;
}

// Translates a `/ws/plugin` `"host_command"` JSON frame into `SoloistCmdBatch` or plugin lifecycle action.
fn apply_host_command(st: SoloistPluginState&, raw: const u8[:], batch: SoloistCmdBatch&) -> bool {
    batch = SoloistCmdBatch { .. };
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    var cmd:    u8[>..] = [];
    var pos_ms: u64     = 0;
    var vol:    u8      = 0;
    var enabled = false;
    var mode: u8 = SOLOIST_REPEAT_OFF;
    var bad_mode = false;
    var idx: i64     = -1;
    var uri: u8[>..] = [];

    json::each_member(r) { key =>
        if key == "type" && json::peek(r) == '"' {
            type_ok = (json::read_string(r, scratch) == "host_command");
        } else if (key == "command" || key == "cmd") && json::peek(r) == '"' {
            cmd.clear();
            cmd.append(json::read_string(r, scratch));
        } else if key == "position_ms" && (json::peek(r) == '-' || (json::peek(r) >= '0' && json::peek(r) <= '9')) {
            pos_ms = max(0, json::read_int(r)) as! u64;
        } else if key == "volume" && (json::peek(r) == '-' || (json::peek(r) >= '0' && json::peek(r) <= '9')) {
            vol = clamp(json::read_int(r), 0, 100) as! u8;
        } else if key == "enabled" && (json::peek(r) == 't' || json::peek(r) == 'f') {
            enabled = json::read_bool(r);
        } else if key == "mode" || key == "repeat_mode" {
            if json::peek(r) == '"' {
                let rp, ok_r = parse_repeat_str(json::read_string(r, scratch));
                if ok_r { mode = rp; } else { bad_mode = true; }
            } else if json::peek(r) == '-' || (json::peek(r) >= '0' && json::peek(r) <= '9') {
                let iv = json::read_int(r);
                if iv >= 0 && iv <= 2 { mode = iv as! u8; } else { bad_mode = true; }
            } else {
                json::skip(r);
            }
        } else if (key == "index" || key == "queue_idx") && (json::peek(r) == '-' || (json::peek(r) >= '0' && json::peek(r) <= '9')) {
            idx = json::read_int(r);
        } else if key == "uri" && json::peek(r) == '"' {
            uri.clear();
            uri.append(json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok && !bad_mode && cmd.len > 0 else { return false; }

    let c = cmd[..];
    if c == "play" { return soloist_cmd_play(batch, uri[..]); }
    if c == "pause" { return soloist_cmd_simple(batch, "pause"); }
    if c == "toggle" {
        if st.status == SOLOIST_STATUS_PLAYING { return soloist_cmd_simple(batch, "pause"); }
        return soloist_cmd_play(batch, uri[..]);
    }
    if c == "next" { return soloist_cmd_simple(batch, "skip_next"); }
    if c == "prev" { return soloist_cmd_simple(batch, "skip_prev"); }
    if c == "seek" { return soloist_cmd_seek(batch, pos_ms); }
    if c == "set_volume" { return soloist_cmd_volume(batch, vol); }
    if c == "set_shuffle" { return soloist_cmd_bool(batch, "set_shuffle", enabled); }
    if c == "set_repeat" { return soloist_cmd_repeat(batch, mode); }
    if c == "play_queue_idx" {
        if idx >= 0 && idx < st.upcoming_count {
            let item .= st.upcoming_queue[idx];
            let quri = fixed_text8(item.uri[..], item.uri_len);
            if quri.len > 0 { return soloist_cmd_play(batch, quri); }
        }
        if uri.len > 0 { return soloist_cmd_play(batch, uri[..]); }
        return true;
    }
    if c == "activate" { return soloist_cmd_simple(batch, "activate"); }
    if c == "deactivate" { return soloist_cmd_simple(batch, "deactivate"); }
    if c == "restart" {
        st.respawn_needed = true;
        st.expired_build = false;
        st.pending_pair = false;
        st.next_spawn_ns = 0;
        st.mark_ui_dirty();
        return true;
    }
    return false;
}

fn clear_pairing_files(st: const SoloistPluginState&) {
    guard st.cfg.data_dir.len > 0 else { return; }
    var dsub: u8[>..] = [];
    join_path(st.cfg.data_dir[..], SOLOIST_DATA_SUBDIR, dsub);
    var p: u8[>..] = [];
    let names = [SOLOIST_WS_ADDR_FILE, SOLOIST_WS_PORT_FILE, "credentials.json", "auth.json"];
    for name in names {
        p.clear();
        join_path(dsub[..], name, p);
        let _ = delete_file(p[..]);
    }
}

// Handles `/ws/plugin` `"host_ui_action"` (`activate`, `deactivate`, `pair`, `unpair`, `reconnect`).
fn apply_host_ui_action(st: SoloistPluginState&, raw: const u8[:], batch: SoloistCmdBatch&) -> bool {
    batch = SoloistCmdBatch { .. };
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    var id_ok = true;
    var action: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "type" && json::peek(r) == '"' {
            type_ok = (json::read_string(r, scratch) == "host_ui_action");
        } else if key == "id" && json::peek(r) == '"' {
            let pid = json::read_string(r, scratch);
            id_ok = (pid.len == 0 || pid == SOLOIST_PLUGIN_ID);
        } else if key == "action" && json::peek(r) == '"' {
            action.clear();
            action.append(json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok && id_ok && action.len > 0 else { return false; }

    let a = action[..];
    if a == "activate" { return soloist_cmd_simple(batch, "activate"); }
    if a == "deactivate" { return soloist_cmd_simple(batch, "deactivate"); }
    if a == "pair" {
        st.pending_pair = true;
        st.pairing_required = true;
        st.expired_build = false;
        st.respawn_needed = true;
        st.next_spawn_ns = 0;
        st.clear_plugin_error();
        st.state_dirty = true;
        st.mark_ui_dirty();
        return true;
    }
    if a == "unpair" {
        clear_pairing_files(st);
        st.sup.terminate();
        st.connected_soloist = false;
        st.logged_in = false;
        st.is_active = false;
        st.status = SOLOIST_STATUS_STOPPED;
        st.pairing_required = true;
        st.pending_pair = false;
        st.respawn_needed = false;
        st.title.clear();
        st.artist.clear();
        st.album.clear();
        st.track_uri.clear();
        st.cover_url.clear();
        st.external_url.clear();
        st.prev_count = 0;
        st.upcoming_count = 0;
        st.clear_plugin_error();
        st.state_dirty = true;
        st.queue_dirty = true;
        st.mark_ui_dirty();
        return true;
    }
    if a == "reconnect" {
        st.expired_build = false;
        st.pairing_required = false;
        st.pending_pair = false;
        st.respawn_needed = true;
        st.next_spawn_ns = 0;
        st.clear_plugin_error();
        st.state_dirty = true;
        st.mark_ui_dirty();
        return true;
    }
    return false;
}

// Handles `/ws/plugin` `"host_shutdown"` and requests clean bridge termination.
fn apply_host_shutdown(st: SoloistPluginState&, raw: const u8[:]) -> bool {
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    var reason: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "type" && json::peek(r) == '"' {
            type_ok = (json::read_string(r, scratch) == "host_shutdown");
        } else if key == "reason" && json::peek(r) == '"' {
            reason.clear();
            reason.append(json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok else { return false; }
    st.shutdown_requested = true;
    bounded_set_trunc(st.shutdown_reason, reason[..]);
    return true;
}

// Dispatches an incoming `/ws/plugin` JSON text message from the Kometa host.
fn apply_host_ws_message(st: SoloistPluginState&, raw: const u8[:], batch: SoloistCmdBatch&) -> bool {
    batch = SoloistCmdBatch { .. };
    var r = json::reader(raw);
    var scratch:  u8[>..] = [];
    var msg_type: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "type" && json::peek(r) == '"' {
            msg_type.clear();
            msg_type.append(json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && msg_type.len > 0 else { return false; }
    let t = msg_type[..];
    if t == "host_config" { return apply_host_config(st, raw); }
    if t == "host_command" { return apply_host_command(st, raw, batch); }
    if t == "host_ui_action" { return apply_host_ui_action(st, raw, batch); }
    if t == "host_shutdown" { return apply_host_shutdown(st, raw); }
    return false;
}

struct SoloistTrackData {
    uri:          u8[..256] = [],
    title:        u8[..256] = [],
    artist:       u8[..128] = [],
    album:        u8[..128] = [],
    cover_url:    u8[..256] = [],
    external_url: u8[..256] = [],
    duration_ms:  u64       = 0,
    source:       u8        = 0,
}

fn parse_status_str(s: const u8[:]) -> u8, bool {
    if s == "stopped" || s == "idle" { return SOLOIST_STATUS_STOPPED, true; }
    if s == "playing" { return SOLOIST_STATUS_PLAYING, true; }
    if s == "paused" { return SOLOIST_STATUS_PAUSED, true; }
    if s == "buffering" { return SOLOIST_STATUS_BUFFERING, true; }
    return SOLOIST_STATUS_STOPPED, false;
}

fn parse_action_bit(s: const u8[:]) -> u16 {
    if s == "play" { return SOLOIST_ACT_PLAY; }
    if s == "pause" { return SOLOIST_ACT_PAUSE; }
    if s == "next" || s == "skip_next" { return SOLOIST_ACT_NEXT; }
    if s == "prev" || s == "skip_prev" || s == "skip_previous" { return SOLOIST_ACT_PREV; }
    if s == "seek" { return SOLOIST_ACT_SEEK; }
    if s == "volume" || s == "set_volume" { return SOLOIST_ACT_VOLUME; }
    if s == "shuffle" || s == "set_shuffle" { return SOLOIST_ACT_SHUFFLE; }
    if s == "repeat" || s == "set_repeat" || s == "set_repeat_context" || s == "set_repeat_track" {
        return SOLOIST_ACT_REPEAT;
    }
    if s == "queue" || s == "add_to_queue" { return SOLOIST_ACT_QUEUE; }
    if s == "toggle" { return SOLOIST_ACT_TOGGLE; }
    return 0;
}

fn parse_queue_source_str(s: const u8[:]) -> u8 {
    if s == "queue" { return SOLOIST_QUEUE_SRC_QUEUE; }
    if s == "autoplay" { return SOLOIST_QUEUE_SRC_AUTOPLAY; }
    return SOLOIST_QUEUE_SRC_CONTEXT;
}

fn derive_spotify_open_url(uri: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    guard starts_with(uri, "spotify:") else { return false; }
    let rest = uri[8..];
    let sep = find(rest, ":");
    guard sep > 0 && sep + 1 < rest.len else { return false; }
    let kind = rest[..sep];
    let id = rest[(sep + 1)..];
    guard kind == "track" || kind == "album" || kind == "episode" || kind == "artist" || kind == "playlist" else {
        return false;
    }
    for b in id {
        let ok_ch = (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-';
        guard ok_ch else { return false; }
    }
    format(out, "https://open.spotify.com/", kind, "/", id);
    return is_safe_https_url(out[..]);
}

fn read_entity_identity_name(r: json::Reader&, scratch: u8[>..]&, out: u8[>..]&) {
    out.clear();
    if json::peek(r) != '{' {
        json::skip(r);
        return;
    }
    json::each_member(r) { k =>
        if k == "name" && json::peek(r) == '"' {
            out.clear();
            out.append(json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
}

fn read_entity_cover(r: json::Reader&, scratch: u8[>..]&, out_url: u8[..256]&) {
    if json::peek(r) != '[' {
        json::skip(r);
        return;
    }
    var best_score: i64 = -1;
    json::each_element(r) {
        if json::peek(r) != '{' {
            json::skip(r);
        } else {
            var u:  u8[>..] = [];
            var sz: u8[>..] = [];
            json::each_member(r) { ck =>
                if ck == "url" && json::peek(r) == '"' {
                    u.clear();
                    u.append(json::read_string(r, scratch));
                } else if ck == "size" && json::peek(r) == '"' {
                    sz.clear();
                    sz.append(json::read_string(r, scratch));
                } else {
                    json::skip(r);
                }
            };
            if is_safe_https_url(u[..]) {
                let score = if sz[..] == "large" { 4 }
                    else if sz[..] == "default" { 3 }
                    else if sz[..] == "xlarge" { 2 }
                    else { 1 };
                if score > best_score {
                    best_score = score;
                    bounded_set_trunc(out_url, u[..]);
                }
            }
        }
    };
}

fn read_entity_creators(r: json::Reader&, scratch: u8[>..]&, out_artist: u8[..128]&) {
    if json::peek(r) != '[' {
        json::skip(r);
        return;
    }
    var joined:   u8[>..] = [];
    var name_buf: u8[>..] = [];
    json::each_element(r) {
        if json::peek(r) != '{' {
            json::skip(r);
        } else {
            json::each_member(r) { ck =>
                if ck == "entity" && json::peek(r) == '{' {
                    json::each_member(r) { ek =>
                        if ek == "decorations" && json::peek(r) == '{' {
                            json::each_member(r) { dk =>
                                if dk == "identity" {
                                    read_entity_identity_name(r, scratch, name_buf);
                                    if name_buf.len > 0 {
                                        if joined.len > 0 { joined.append(", "); }
                                        joined.append(name_buf[..]);
                                    }
                                } else {
                                    json::skip(r);
                                }
                            };
                        } else {
                            json::skip(r);
                        }
                    };
                } else if ck == "name" && json::peek(r) == '"' {
                    let n = json::read_string(r, scratch);
                    if n.len > 0 {
                        if joined.len > 0 { joined.append(", "); }
                        joined.append(n);
                    }
                } else {
                    json::skip(r);
                }
            };
        }
    };
    if joined.len > 0 {
        bounded_set_trunc(out_artist, joined[..]);
    }
}

fn read_entity_parent_album(r: json::Reader&, scratch: u8[>..]&, out_album: u8[..128]&) {
    if json::peek(r) != '{' {
        json::skip(r);
        return;
    }
    var name_buf: u8[>..] = [];
    json::each_member(r) { k =>
        if k == "entity" && json::peek(r) == '{' {
            json::each_member(r) { ek =>
                if ek == "decorations" && json::peek(r) == '{' {
                    json::each_member(r) { dk =>
                        if dk == "identity" {
                            read_entity_identity_name(r, scratch, name_buf);
                            if name_buf.len > 0 { bounded_set_trunc(out_album, name_buf[..]); }
                        } else {
                            json::skip(r);
                        }
                    };
                } else {
                    json::skip(r);
                }
            };
        } else {
            json::skip(r);
        }
    };
}

fn read_entity_decorations(r: json::Reader&, scratch: u8[>..]&, out: SoloistTrackData&) {
    if json::peek(r) != '{' {
        json::skip(r);
        return;
    }
    var name_buf: u8[>..] = [];
    json::each_member(r) { dk =>
        if dk == "identity" {
            read_entity_identity_name(r, scratch, name_buf);
            if name_buf.len > 0 { bounded_set_trunc(out.title, name_buf[..]); }
        } else if dk == "visual_identity" && json::peek(r) == '{' {
            json::each_member(r) { vk =>
                if vk == "cover" { read_entity_cover(r, scratch, out.cover_url); }
                else { json::skip(r); }
            };
        } else if dk == "parent" {
            read_entity_parent_album(r, scratch, out.album);
        } else if dk == "creators" {
            read_entity_creators(r, scratch, out.artist);
        } else if dk == "playback" && json::peek(r) == '{' {
            json::each_member(r) { pk =>
                if pk == "duration_ms" && (json::peek(r) == '-' || (json::peek(r) >= '0' && json::peek(r) <= '9')) {
                    out.duration_ms = max(0, json::read_int(r)) as! u64;
                } else {
                    json::skip(r);
                }
            };
        } else {
            json::skip(r);
        }
    };
}

fn read_soloist_entity(r: json::Reader&, scratch: u8[>..]&, out: SoloistTrackData&) {
    out = SoloistTrackData { .. };
    if json::peek(r) != '{' {
        json::skip(r);
        return;
    }
    json::each_member(r) { k =>
        if (k == "uri" || k == "uid" || k == "track_uri") && json::peek(r) == '"' {
            bounded_set_trunc(out.uri, json::read_string(r, scratch));
        } else if (k == "title" || k == "name") && json::peek(r) == '"' {
            bounded_set_trunc(out.title, json::read_string(r, scratch));
        } else if k == "artist" && json::peek(r) == '"' {
            bounded_set_trunc(out.artist, json::read_string(r, scratch));
        } else if k == "album" {
            if json::peek(r) == '"' {
                bounded_set_trunc(out.album, json::read_string(r, scratch));
            } else if json::peek(r) == '{' {
                var abuf: u8[>..] = [];
                read_entity_identity_name(r, scratch, abuf);
                if abuf.len > 0 { bounded_set_trunc(out.album, abuf[..]); }
            } else {
                json::skip(r);
            }
        } else if k == "duration_ms" && (json::peek(r) == '-' || (json::peek(r) >= '0' && json::peek(r) <= '9')) {
            out.duration_ms = max(0, json::read_int(r)) as! u64;
        } else if k == "source" && json::peek(r) == '"' {
            out.source = parse_queue_source_str(json::read_string(r, scratch));
        } else if k == "cover_url" && json::peek(r) == '"' {
            let u = json::read_string(r, scratch);
            if is_safe_https_url(u) { bounded_set_trunc(out.cover_url, u); }
        } else if k == "external_url" && json::peek(r) == '"' {
            let u = json::read_string(r, scratch);
            if is_safe_https_url(u) { bounded_set_trunc(out.external_url, u); }
        } else if k == "decorations" {
            read_entity_decorations(r, scratch, out);
        } else {
            json::skip(r);
        }
    };
    if out.external_url.len == 0 && out.uri.len > 0 {
        var open_u: u8[>..] = [];
        if derive_spotify_open_url(out.uri[..], open_u) {
            bounded_set_trunc(out.external_url, open_u[..]);
        }
    }
}

fn apply_track_data_to_state(st: SoloistPluginState&, td: const SoloistTrackData&) {
    bounded_set_trunc(st.track_uri, td.uri[..]);
    bounded_set_trunc(st.title, td.title[..]);
    bounded_set_trunc(st.artist, td.artist[..]);
    bounded_set_trunc(st.album, td.album[..]);
    bounded_set_trunc(st.cover_url, td.cover_url[..]);
    bounded_set_trunc(st.external_url, td.external_url[..]);
    st.duration_ms = td.duration_ms;
}

fn to_queue_item(td: const SoloistTrackData&) -> SoloistQueueItem {
    var qi = SoloistQueueItem { .. };
    fixed_set8(qi.uri[..], qi.uri_len, td.uri[..]);
    fixed_set8(qi.title[..], qi.title_len, td.title[..]);
    fixed_set8(qi.artist[..], qi.artist_len, td.artist[..]);
    fixed_set8(qi.album[..], qi.album_len, td.album[..]);
    qi.duration_ms = td.duration_ms;
    qi.source = td.source;
    return qi;
}

fn read_soloist_position_obj(r: json::Reader&, st: SoloistPluginState&) {
    if json::peek(r) != '{' {
        json::skip(r);
        return;
    }
    json::each_member(r) { pk =>
        let ch = json::peek(r);
        let is_num = (ch == '-' || (ch >= '0' && ch <= '9'));
        if pk == "position_ms" && is_num {
            st.position_ms = max(0, json::read_int(r)) as! u64;
        } else if pk == "timestamp_ms" && is_num {
            st.timestamp_ms = max(0, json::read_int(r)) as! u64;
        } else if pk == "speed" && is_num {
            st.speed = json::read_number(r) as! f32;
        } else {
            json::skip(r);
        }
    };
}

fn read_soloist_options_obj(r: json::Reader&, scratch: u8[>..]&, st: SoloistPluginState&) {
    if json::peek(r) != '{' {
        json::skip(r);
        return;
    }
    json::each_member(r) { ok =>
        if ok == "shuffle" && (json::peek(r) == 't' || json::peek(r) == 'f') {
            st.shuffle = json::read_bool(r);
        } else if ok == "repeat" {
            if json::peek(r) == '"' {
                let rp, ok_r = parse_repeat_str(json::read_string(r, scratch));
                if ok_r { st.repeat = rp; }
            } else if json::peek(r) == '-' || (json::peek(r) >= '0' && json::peek(r) <= '9') {
                st.repeat = clamp(json::read_int(r), 0, 2) as! u8;
            } else {
                json::skip(r);
            }
        } else {
            json::skip(r);
        }
    };
}

fn read_soloist_actions(r: json::Reader&, scratch: u8[>..]&) -> u16 {
    let pk = json::peek(r);
    if pk == '[' {
        var mask: u16 = 0;
        json::each_element(r) {
            if json::peek(r) == '"' { mask |= parse_action_bit(json::read_string(r, scratch)); }
            else { json::skip(r); }
        };
        return mask;
    }
    if pk == '{' {
        var mask: u16 = 0;
        json::each_member(r) { ak =>
            let apk = json::peek(r);
            if apk == 't' || apk == 'f' {
                if json::read_bool(r) { mask |= parse_action_bit(ak); }
            } else {
                json::skip(r);
            }
        };
        return mask;
    }
    if pk == '-' || (pk >= '0' && pk <= '9') {
        return clamp(json::read_int(r), 0, 65535) as! u16;
    }
    json::skip(r);
    return 0;
}

fn read_soloist_queue_list(
    r:       json::Reader&,
    scratch: u8[>..]&,
    dst:     SoloistQueueItem[:],
    out_len: i64&,
) {
    out_len = 0;
    if json::peek(r) != '[' {
        json::skip(r);
        return;
    }
    var td = SoloistTrackData { .. };
    json::each_element(r) {
        if json::peek(r) == '{' && out_len < dst.len {
            read_soloist_entity(r, scratch, td);
            dst[out_len] = to_queue_item(td);
            out_len += 1;
        } else {
            json::skip(r);
        }
    };
}

// Applies an incoming Spotify Soloist local WebSocket JSON event to `st`.
fn soloist_ws_apply_event(st: SoloistPluginState&, raw: const u8[:]) -> bool {
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var ev_type: u8[>..] = [];
    var nested_td = SoloistTrackData { .. };
    var top_td = SoloistTrackData { .. };
    var has_nested_track = false;
    var has_top_track = false;
    var seen_top_cover = false;
    var err_code: u8[>..] = [];
    var err_msg:  u8[>..] = [];
    var err_url:  u8[>..] = [];
    var has_err_flag = false;

    json::each_member(r) { key =>
        let pk = json::peek(r);
        let is_num = (pk == '-' || (pk >= '0' && pk <= '9'));
        let is_bool = (pk == 't' || pk == 'f');
        if key == "type" && pk == '"' {
            ev_type.clear();
            ev_type.append(json::read_string(r, scratch));
        } else if key == "logged_in" && is_bool {
            st.logged_in = json::read_bool(r);
            st.pairing_required = !st.logged_in;
            if st.logged_in {
                st.sup.pairing_hint = false;
                st.clear_plugin_error();
            } else {
                st.is_active = false;
            }
        } else if key == "is_active" && is_bool {
            st.is_active = json::read_bool(r);
        } else if key == "device_name" && pk == '"' {
            bounded_set_trunc(st.device_name, json::read_string(r, scratch));
        } else if key == "status" && pk == '"' {
            let sc, ok_s = parse_status_str(json::read_string(r, scratch));
            if ok_s { st.status = sc; }
        } else if (key == "item" || key == "track") && pk == '{' {
            read_soloist_entity(r, scratch, nested_td);
            has_nested_track = true;
        } else if key == "position" && pk == '{' {
            read_soloist_position_obj(r, st);
        } else if key == "position_ms" && is_num {
            st.position_ms = max(0, json::read_int(r)) as! u64;
        } else if key == "timestamp_ms" && is_num {
            st.timestamp_ms = max(0, json::read_int(r)) as! u64;
        } else if key == "speed" && is_num {
            st.speed = json::read_number(r) as! f32;
        } else if key == "volume" && is_num {
            st.volume = clamp(json::read_int(r), 0, 100) as! u8;
        } else if key == "options" && pk == '{' {
            read_soloist_options_obj(r, scratch, st);
        } else if (key == "shuffle" || key == "enabled") && is_bool {
            st.shuffle = json::read_bool(r);
        } else if key == "repeat" || key == "mode" {
            if pk == '"' {
                let rp, ok_r = parse_repeat_str(json::read_string(r, scratch));
                if ok_r { st.repeat = rp; }
            } else if is_num {
                st.repeat = clamp(json::read_int(r), 0, 2) as! u8;
            } else {
                json::skip(r);
            }
        } else if key == "available_actions" || key == "actions_mask" {
            st.available_actions = read_soloist_actions(r, scratch);
        } else if key == "previous" {
            read_soloist_queue_list(r, scratch, st.prev_queue[..], st.prev_count);
            st.queue_dirty = true;
        } else if key == "upcoming" {
            read_soloist_queue_list(r, scratch, st.upcoming_queue[..], st.upcoming_count);
            st.queue_dirty = true;
        } else if (key == "uri" || key == "track_uri") && pk == '"' {
            bounded_set_trunc(top_td.uri, json::read_string(r, scratch));
            has_top_track = true;
        } else if (key == "title" || key == "name") && pk == '"' {
            bounded_set_trunc(top_td.title, json::read_string(r, scratch));
            has_top_track = true;
        } else if key == "artist" && pk == '"' {
            bounded_set_trunc(top_td.artist, json::read_string(r, scratch));
            has_top_track = true;
        } else if key == "album" && pk == '"' {
            bounded_set_trunc(top_td.album, json::read_string(r, scratch));
            has_top_track = true;
        } else if key == "duration_ms" && is_num {
            top_td.duration_ms = max(0, json::read_int(r)) as! u64;
            has_top_track = true;
        } else if key == "cover_url" && pk == '"' {
            seen_top_cover = true;
            let u = json::read_string(r, scratch);
            if is_safe_https_url(u) { bounded_set_trunc(top_td.cover_url, u); }
            has_top_track = true;
        } else if key == "external_url" && pk == '"' {
            let u = json::read_string(r, scratch);
            if is_safe_https_url(u) { bounded_set_trunc(top_td.external_url, u); }
            has_top_track = true;
        } else if key == "decorations" && pk == '{' {
            read_entity_decorations(r, scratch, top_td);
            has_top_track = true;
        } else if key == "code" && pk == '"' {
            err_code.clear();
            err_code.append(json::read_string(r, scratch));
        } else if (key == "message" || key == "error") && pk == '"' {
            err_msg.clear();
            err_msg.append(json::read_string(r, scratch));
            has_err_flag = true;
        } else if key == "action_url" && pk == '"' {
            err_url.clear();
            err_url.append(json::read_string(r, scratch));
        } else if key == "ok" && is_bool && !json::read_bool(r) {
            has_err_flag = true;
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && ev_type.len > 0 else { return false; }

    let t = ev_type[..];
    if t == "error" || (t == "command_result" && has_err_flag) {
        let code = if err_code.len > 0 { err_code[..] } else { "soloist_error" };
        let msg = if err_msg.len > 0 { err_msg[..] } else { "Soloist reported an error" };
        st.set_plugin_error(code, msg, err_url[..]);
        return true;
    }
    if has_nested_track {
        apply_track_data_to_state(st, nested_td);
    } else if (t == "track" || t == "track_changed") && has_top_track {
        if top_td.external_url.len == 0 && top_td.uri.len > 0 {
            var open_u: u8[>..] = [];
            if derive_spotify_open_url(top_td.uri[..], open_u) {
                bounded_set_trunc(top_td.external_url, open_u[..]);
            }
        }
        apply_track_data_to_state(st, top_td);
    } else if seen_top_cover {
        bounded_set_trunc(st.cover_url, top_td.cover_url[..]);
    }
    if t != "queue" && t != "queue_changed" && t != "context_changed" && t != "command_result" {
        st.state_dirty = true;
    }
    if t == "auth_state" || t == "logged_in" || t == "playback_state" || t == "state" ||
        t == "playback_changed" || t == "playback" || t == "track_changed" || t == "track" ||
        t == "device_changed" {
        st.mark_ui_dirty();
    }
    return true;
}
