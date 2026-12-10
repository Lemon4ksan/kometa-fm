// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Non-blocking localhost HTTP/1.1 + RFC 6455 WebSocket hub thread.
// NOTE: Strictly isolated from `engine.goose` / `ingest.goose` / `kometa_audio` so
// `thread_fn hub_worker` never pulls in non-flat audio globals.
namespace kometa_daemon;

import std;
import os;
import json;
import kometa_ipc from "../ipc";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace core = wing_core;
namespace http = wing_http;
namespace net = wing_net;
namespace rfc = wing_rfc;
namespace rt = wing_realtime;
namespace wire = wing_wire;

const HUB_MAX_CONNS:   i64         = 16;
const HUB_RX_CAP:      i64         = 24576;
const HUB_CFG_WAIT_MS: i64         = 2500;
const HUB_LOOP_HOST:   const u8[:] = "127.0.0.1";

// Configuration passed to `thread_spawn(hub_worker, args)`.
struct HubArgs {
    port:             u16    = 0,
    api_token:        u8[64] = [0; 64],
    api_token_len:    u8     = 0,
    plugin_token:     u8[64] = [0; 64],
    plugin_token_len: u8     = 0,
}

enum HubConnKind {
    Free,
    Http,
    Ws,
    PluginWs,
}

struct HubConn {
    kind:                 HubConnKind    = HubConnKind.Free,
    fd:                   i64            = -1,
    sub_state:            bool           = false,
    sub_vis:              bool           = false,
    sub_plugin_ui:        bool           = false,
    ws_authed:            bool           = false,
    plugin_id:            u8[32]         = [0; 32],
    plugin_id_len:        u8             = 0,
    pending_cfg_req_id:   u64            = 0,
    pending_cfg_close:    bool           = false,
    pending_cfg_start_ms: i64            = 0,
    rx_buf:               u8[HUB_RX_CAP] = [0; HUB_RX_CAP],
    rx_len:               i64            = 0,
}

fn hub_send_all(fd: i64, data: const u8[:]) -> bool {
    var off:     i64 = 0;
    var retries: i64 = 0;
    while off < data.len {
        let sent = net::tcp_send(fd, data[off..]);
        if sent > 0 {
            off += sent;
            retries = 0;
        } else if sent == -2 {
            retries += 1;
            guard retries < 64 else { return false; }
            sleep_ms(1);
        } else {
            return false;
        }
    }
    return true;
}

fn hub_send_http(
    fd:           i64,
    status:       u16,
    content_type: const u8[:],
    body:         const u8[:],
    close_conn:   bool = true,
) -> bool {
    var hdrs = http::HeaderMap { .. };
    http::set_header(hdrs, "Content-Type", content_type);
    http::set_header(hdrs, "Connection", if close_conn { "close" } else { "keep-alive" });
    var resp: u8[>..] = [];
    guard wire::encode_h1_response(status, "", "", hdrs, body, false, resp) else { return false; }
    return hub_send_all(fd, resp[..]);
}

fn hub_close_conn(c: HubConn&) {
    if c.fd > 0 {
        net::tcp_close(c.fd);
    }
    c.kind = HubConnKind.Free;
    c.fd = -1;
    c.sub_state = false;
    c.sub_vis = false;
    c.sub_plugin_ui = false;
    c.ws_authed = false;
    c.plugin_id_len = 0;
    c.pending_cfg_req_id = 0;
    c.pending_cfg_close = false;
    c.pending_cfg_start_ms = 0;
    c.rx_len = 0;
}

fn hub_close_plugin_conn(c: HubConn&, notify_disconnect: bool, reason: const u8[:]) {
    if notify_disconnect && c.kind == HubConnKind.PluginWs && c.plugin_id_len > 0 {
        var dm = kometa_ipc::PluginDisconnectMsg { exit_code: 0, .. };
        kometa_ipc::ipc_set_text8(dm.id, dm.id_len, kometa_ipc::ipc_text(c.plugin_id, c.plugin_id_len));
        kometa_ipc::ipc_set_text8(dm.reason, dm.reason_len, reason);
        let _ = qput(dm);
    }
    hub_close_conn(c);
}

enum HubTopic {
    State,
    Vis,
    PluginUi,
}

fn hub_broadcast_ws(
    conns:       HubConn[HUB_MAX_CONNS]&,
    topic:       HubTopic,
    payload:     const u8[:],
    sub_changed: bool&,
) {
    guard payload.len > 0 && payload.len + 14 <= 65536 else { return; }
    let opcode = if topic == HubTopic.Vis { rfc::WS_OPCODE_BINARY } else { rfc::WS_OPCODE_TEXT };
    var ws_frame: u8[..65536] = [];
    let no_mask: u8[4] = [0; 4];
    rt::encode_ws_frame(ws_frame, opcode, payload, false, no_mask, true);
    for i in HUB_MAX_CONNS {
        if conns[i].kind != HubConnKind.Ws { continue; }
        let want = match topic {
            State => conns[i].sub_state,
            Vis => conns[i].sub_vis,
            PluginUi => conns[i].sub_plugin_ui,
        };
        if !want { continue; }
        if !hub_send_all(conns[i].fd, ws_frame[..]) {
            if conns[i].sub_vis {
                sub_changed = true;
            }
            hub_close_conn(conns[i]);
        }
    }
}

fn hub_count_vis_subs(conns: const HubConn[HUB_MAX_CONNS]&) -> i32 {
    var n: i32 = 0;
    for i in HUB_MAX_CONNS {
        if conns[i].kind == HubConnKind.Ws && conns[i].sub_vis {
            n += 1;
        }
    }
    return n;
}

fn hub_compact_rx(c: HubConn&, drop: i64) {
    guard drop > 0 && drop <= c.rx_len else { return; }
    let rem = c.rx_len - drop;
    for i in rem {
        c.rx_buf[i] = c.rx_buf[drop + i];
    }
    c.rx_len = rem;
}

fn hub_trim_ows(s: const u8[:]) -> const u8[:] {
    var lo: i64 = 0;
    var hi: i64 = s.len;
    while lo < hi && (s[lo] == ' ' || s[lo] == '\t') { lo += 1; }
    while hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t') { hi -= 1; }
    return s[lo..hi];
}

fn hub_const_time_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len == 0 || a.len != b.len { return false; }
    var diff: u8 = 0;
    for i in a.len {
        diff |= a[i] ^ b[i];
    }
    return diff == 0;
}

fn hub_parse_port_str(s: const u8[:]) -> u16, bool {
    guard s.len > 0 && s.len <= 5 else { return 0, false; }
    var acc: i64 = 0;
    for b in s {
        guard b >= '0' && b <= '9' else { return 0, false; }
        acc = acc * 10 + (b - '0');
    }
    guard acc >= 1 && acc <= 65535 else { return 0, false; }
    return acc as! u16, true;
}

fn hub_is_loopback_host(host_raw: const u8[:], bound_port: u16) -> bool {
    let h = hub_trim_ows(host_raw);
    guard h.len > 0 else { return false; }
    for b in h {
        if b <= 0x20 || b == '/' || b == '\\' || b == '@' || b == '?' || b == '#' {
            return false;
        }
    }
    if h[0] == '[' {
        guard h.len >= 5 && h[..5] == "[::1]" else { return false; }
        if h.len == 5 { return true; }
        guard h[5] == ':' else { return false; }
        let p, ok_p = hub_parse_port_str(h[6..]);
        return ok_p && (bound_port == 0 || p == bound_port);
    }
    var colon: i64 = -1;
    for b, i in h {
        if b == ':' {
            guard colon < 0 else { return false; }
            colon = i;
        }
    }
    let name = if colon >= 0 { h[..colon] } else { h };
    guard name == "127.0.0.1" || core::eq_ascii_fold(name, "localhost") else { return false; }
    if colon >= 0 {
        let p, ok_p = hub_parse_port_str(h[(colon + 1)..]);
        return ok_p && (bound_port == 0 || p == bound_port);
    }
    return true;
}

fn hub_check_loopback_csrf(head: const u8[:], bound_port: u16) -> bool {
    let host_v, host_cnt = rt::find_http1_header_counted(head, "Host");
    guard host_cnt == 1 && hub_is_loopback_host(host_v, bound_port) else { return false; }
    let _, orig_cnt = rt::find_http1_header_counted(head, "Origin");
    guard orig_cnt == 0 else { return false; }
    let sfs_v, sfs_cnt = rt::find_http1_header_counted(head, "Sec-Fetch-Site");
    guard sfs_cnt <= 1 else { return false; }
    if sfs_cnt == 1 {
        let sfs = hub_trim_ows(sfs_v);
        guard core::eq_ascii_fold(sfs, "none") || core::eq_ascii_fold(sfs, "same-origin") else {
            return false;
        }
    }
    return true;
}

fn hub_check_api_token(head: const u8[:], api_token: const u8[:]) -> bool {
    if api_token.len == 0 { return true; }
    let tok_v, tok_cnt = rt::find_http1_header_counted(head, "X-Kometa-Token");
    guard tok_cnt == 1 else { return false; }
    return hub_const_time_eq(hub_trim_ows(tok_v), api_token);
}

fn hub_check_json_content_type(head: const u8[:], require_present: bool) -> bool {
    let ct_v, ct_cnt = rt::find_http1_header_counted(head, "Content-Type");
    guard ct_cnt <= 1 else { return false; }
    if ct_cnt == 0 { return !require_present; }
    let trimmed = hub_trim_ows(ct_v);
    var semi: i64 = -1;
    for b, i in trimmed {
        if b == ';' { semi = i; break; }
    }
    let media = hub_trim_ows(if semi >= 0 { trimmed[..semi] } else { trimmed });
    return core::eq_ascii_fold(media, "application/json");
}

fn hub_check_apo_content_type(head: const u8[:]) -> bool {
    let ct_v, ct_cnt = rt::find_http1_header_counted(head, "Content-Type");
    guard ct_cnt <= 1 else { return false; }
    if ct_cnt == 0 { return true; }
    let trimmed = hub_trim_ows(ct_v);
    var semi: i64 = -1;
    for b, i in trimmed {
        if b == ';' { semi = i; break; }
    }
    let media = hub_trim_ows(if semi >= 0 { trimmed[..semi] } else { trimmed });
    return core::eq_ascii_fold(media, "text/plain") || core::eq_ascii_fold(media, "application/json");
}

fn hub_check_plugin_bearer(head: const u8[:], plugin_token: const u8[:]) -> bool {
    guard plugin_token.len > 0 else { return false; }
    let auth_v, auth_cnt = rt::find_http1_header_counted(head, "Authorization");
    guard auth_cnt == 1 else { return false; }
    let a = hub_trim_ows(auth_v);
    guard a.len > 7 && core::eq_ascii_fold(a[..7], "bearer ") else { return false; }
    return hub_const_time_eq(hub_trim_ows(a[7..]), plugin_token);
}

fn hub_handle_ws_upgrade(
    c:              HubConn&,
    head:           const u8[:],
    state_json:     const u8[:],
    plugin_ui_json: const u8[:],
    api_token:      const u8[:],
) -> bool {
    let key, ok_ws = rt::validate_ws_upgrade_headers(head);
    guard ok_ws else {
        let _ = hub_send_http(c.fd, 400, "text/plain", "bad websocket upgrade", true);
        return false;
    }

    var accept_key: u8[..64] = [];
    rt::compute_websocket_accept(key, accept_key);
    var hdrs = http::HeaderMap { .. };
    http::set_header(hdrs, "Upgrade", "websocket");
    http::set_header(hdrs, "Connection", "Upgrade");
    http::set_header(hdrs, "Sec-WebSocket-Accept", accept_key[..]);
    var resp: u8[..512] = [];
    guard wire::encode_h1_response(101, "", "", hdrs, "", false, resp) else { return false; }
    guard hub_send_all(c.fd, resp[..]) else { return false; }

    c.kind = HubConnKind.Ws;
    c.sub_state = true;
    c.sub_vis = false;
    c.sub_plugin_ui = true;
    c.ws_authed = (api_token.len == 0) || hub_check_api_token(head, api_token);

    if state_json.len > 0 && state_json.len + 14 <= 65536 {
        var ws_frame: u8[..65536] = [];
        let no_mask: u8[4] = [0; 4];
        rt::encode_ws_frame(ws_frame, rfc::WS_OPCODE_TEXT, state_json, false, no_mask, true);
        if !hub_send_all(c.fd, ws_frame[..]) { return false; }
    }
    if plugin_ui_json.len > 0 && plugin_ui_json.len + 14 <= 65536 {
        var ws_frame: u8[..65536] = [];
        let no_mask: u8[4] = [0; 4];
        rt::encode_ws_frame(ws_frame, rfc::WS_OPCODE_TEXT, plugin_ui_json, false, no_mask, true);
        if !hub_send_all(c.fd, ws_frame[..]) { return false; }
    }
    return true;
}

fn hub_handle_plugin_ws_upgrade(
    c:            HubConn&,
    head:         const u8[:],
    plugin_token: const u8[:],
) -> bool {
    guard hub_check_plugin_bearer(head, plugin_token) else {
        let _ = hub_send_http(c.fd, 401, "text/plain", "unauthorized", true);
        return false;
    }
    let key, ok_ws = rt::validate_ws_upgrade_headers(head);
    guard ok_ws else {
        let _ = hub_send_http(c.fd, 400, "text/plain", "bad websocket upgrade", true);
        return false;
    }

    var accept_key: u8[..64] = [];
    rt::compute_websocket_accept(key, accept_key);
    var hdrs = http::HeaderMap { .. };
    http::set_header(hdrs, "Upgrade", "websocket");
    http::set_header(hdrs, "Connection", "Upgrade");
    http::set_header(hdrs, "Sec-WebSocket-Accept", accept_key[..]);
    var resp: u8[..512] = [];
    guard wire::encode_h1_response(101, "", "", hdrs, "", false, resp) else { return false; }
    guard hub_send_all(c.fd, resp[..]) else { return false; }

    c.kind = HubConnKind.PluginWs;
    c.sub_state = false;
    c.sub_vis = false;
    c.sub_plugin_ui = false;
    c.ws_authed = true;
    c.plugin_id_len = 0;
    return true;
}

fn hub_parse_preset_post(body: const u8[:], out_cmd: kometa_ipc::DaemonCmd&) -> bool {
    out_cmd = kometa_ipc::DaemonCmd { .. };
    var r = json::reader(body);
    var scratch: u8[>..] = [];
    var kind = kometa_ipc::DaemonCmdKind.EqLoadPreset;
    var bad_action = false;
    var name_seen = false;
    json::each_member(r) { key =>
        if key == "action" {
            let a = json::read_string(r, scratch);
            if a == "load" {
                kind = kometa_ipc::DaemonCmdKind.EqLoadPreset;
            } else if a == "save" {
                kind = kometa_ipc::DaemonCmdKind.EqSavePreset;
            } else if a == "delete" {
                kind = kometa_ipc::DaemonCmdKind.EqDeletePreset;
            } else {
                bad_action = true;
            }
        } else if key == "name" {
            let nm = json::read_string(r, scratch);
            kometa_ipc::ipc_set_text16(out_cmd.text, out_cmd.text_len, nm);
            name_seen = nm.len > 0 && nm.len <= 64;
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && !bad_action && name_seen else { return false; }
    out_cmd.kind = kind;
    return true;
}

fn hub_parse_playlist_post(body: const u8[:], out_cmd: kometa_ipc::DaemonCmd&) -> bool {
    out_cmd = kometa_ipc::DaemonCmd { .. };
    var r = json::reader(body);
    var scratch: u8[>..] = [];
    var kind = kometa_ipc::DaemonCmdKind.PlaylistLoad;
    var bad_action = false;
    var name_seen = false;
    json::each_member(r) { key =>
        if key == "action" {
            let a = json::read_string(r, scratch);
            if a == "load" {
                kind = kometa_ipc::DaemonCmdKind.PlaylistLoad;
            } else if a == "save" {
                kind = kometa_ipc::DaemonCmdKind.PlaylistSave;
            } else if a == "new" {
                kind = kometa_ipc::DaemonCmdKind.PlaylistNew;
            } else if a == "delete" {
                kind = kometa_ipc::DaemonCmdKind.PlaylistDelete;
            } else {
                bad_action = true;
            }
        } else if key == "name" {
            let nm = json::read_string(r, scratch);
            kometa_ipc::ipc_set_text16(out_cmd.text, out_cmd.text_len, nm);
            name_seen = nm.len > 0 && nm.len <= 512;
        } else if key == "play" {
            out_cmd.arg_bool = json::read_bool(r);
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && !bad_action && name_seen else { return false; }
    out_cmd.kind = kind;
    return true;
}

inline fn hub_find_byte(s: const u8[:], ch: u8) -> i64 {
    for b, i in s {
        if b == ch { return i; }
    }
    return -1;
}

struct HubHttpReq {
    method:      const u8[:] = "",
    path:        const u8[:] = "",
    head:        const u8[:] = "",
    body:        const u8[:] = "",
    close_after: bool        = false,
    consumed:    i64         = 0,
}

fn hub_parse_http_req(raw: const u8[:]) -> HubHttpReq, i32 {
    var out = HubHttpReq { .. };
    let hdr_end = core::fast_find_crlfcrlf(raw);
    if hdr_end < 0 {
        if raw.len >= HUB_RX_CAP { return out, -1; }
        return out, 0;
    }
    let head = raw[..hdr_end];
    let rl_end = core::find_crlf(head);
    let req_line = if rl_end >= 0 { head[..rl_end] } else { head };
    let sp1 = hub_find_byte(req_line, ' ');
    guard sp1 > 0 else { return out, -1; }
    out.method = req_line[..sp1];
    let rest = req_line[(sp1 + 1)..];
    let sp2 = hub_find_byte(rest, ' ');
    guard sp2 > 0 else { return out, -1; }
    let target = rest[..sp2];
    let qm = hub_find_byte(target, '?');
    out.path = if qm >= 0 { target[..qm] } else { target };
    out.head = head;

    let _, te_cnt = rt::find_http1_header_counted(head, "Transfer-Encoding");
    guard te_cnt == 0 else { return out, -1; }
    var clen: i64 = 0;
    let cl_val, cl_cnt = rt::find_http1_header_counted(head, "Content-Length");
    guard cl_cnt <= 1 else { return out, -1; }
    if cl_cnt == 1 && cl_val.len > 0 {
        let parsed, ok_cl = cl_val.parse_i64_dec();
        guard ok_cl && parsed >= 0 && parsed <= HUB_RX_CAP - (hdr_end + 4) else { return out, -1; }
        clen = parsed;
    }
    let total = hdr_end + 4 + clen;
    guard total <= HUB_RX_CAP else { return out, -1; }
    if raw.len < total { return out, 0; }

    let conn_v, conn_cnt = rt::find_http1_header_counted(head, "Connection");
    out.close_after = (conn_cnt >= 1 && core::eq_ascii_fold(conn_v, "close"));
    out.body = raw[(hdr_end + 4)..total];
    out.consumed = total;
    return out, 1;
}

fn hub_extract_json_str(raw: const u8[:], want_key: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    guard raw.len > 0 else { return false; }
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var found = false;
    json::each_member(r) { key =>
        if key == want_key && json::peek(r) == '"' {
            out.clear();
            out.append(json::read_string(r, scratch));
            found = true;
        } else {
            json::skip(r);
        }
    };
    return json::finish(r) && found;
}

fn hub_extract_source_subpath(path: const u8[:], suffix: const u8[:]) -> const u8[:], bool {
    let prefix: const u8[:] = "/api/v1/sources/";
    guard path.len > prefix.len + suffix.len else { return "", false; }
    guard path[..prefix.len] == prefix && path[(path.len - suffix.len)..] == suffix else {
        return "", false;
    }
    let id = path[prefix.len..(path.len - suffix.len)];
    guard kometa_ipc::is_valid_plugin_id(id) else { return "", false; }
    return id, true;
}

fn hub_parse_source_action_post(
    url_id:  const u8[:],
    body:    const u8[:],
    out_cmd: kometa_ipc::DaemonCmd&,
) -> bool {
    out_cmd = kometa_ipc::DaemonCmd { .. };
    guard body.len > 0 && body.len <= 512 else { return false; }
    var r = json::reader(body);
    var scratch:  u8[>..] = [];
    var act_buf:  u8[>..] = [];
    var id_buf:   u8[>..] = [];
    var node_buf: u8[>..] = [];
    var uia_buf:  u8[>..] = [];
    var val_buf:  u8[>..] = [];
    var has_val = false;
    json::each_member(r) { key =>
        if key == "action" {
            act_buf.clear();
            act_buf.append(json::read_string(r, scratch));
        } else if key == "id" {
            id_buf.clear();
            id_buf.append(json::read_string(r, scratch));
        } else if key == "node_id" {
            node_buf.clear();
            node_buf.append(json::read_string(r, scratch));
        } else if key == "ui_action" {
            uia_buf.clear();
            uia_buf.append(json::read_string(r, scratch));
        } else if key == "value" {
            let ch = json::peek(r);
            val_buf.clear();
            if ch == '"' {
                val_buf.append(json::read_string(r, scratch));
                has_val = true;
            } else if ch == 't' || ch == 'f' {
                val_buf.append(if json::read_bool(r) { "true" } else { "false" });
                has_val = true;
            } else if ch == '-' || (ch >= '0' && ch <= '9') {
                val_buf.append(str(json::read_number(r)));
                has_val = true;
            } else {
                json::skip(r);
            }
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) else { return false; }

    let is_ui_node = node_buf.len > 0 || (id_buf.len > 0 && id_buf[..] != url_id);
    if is_ui_node {
        out_cmd.kind = kometa_ipc::DaemonCmdKind.SourceUiAction;
        kometa_ipc::ipc_set_text16(out_cmd.text, out_cmd.text_len, body);
        return true;
    }
    if act_buf[..] == "activate" || act_buf[..] == "start" {
        out_cmd.kind = kometa_ipc::DaemonCmdKind.SourceActivate;
        kometa_ipc::ipc_set_text16(out_cmd.text, out_cmd.text_len, url_id);
        return true;
    }
    if act_buf[..] == "deactivate" || act_buf[..] == "stop" {
        out_cmd.kind = kometa_ipc::DaemonCmdKind.SourceDeactivate;
        return true;
    }
    if act_buf[..] == "restart" {
        out_cmd.kind = kometa_ipc::DaemonCmdKind.SourceRestart;
        kometa_ipc::ipc_set_text16(out_cmd.text, out_cmd.text_len, url_id);
        return true;
    }
    guard act_buf.len > 0 else { return false; }
    var synth: u8[>..] = [];
    synth.push('{');
    kometa_ipc::json_kv_str(synth, false, "id", act_buf[..]);
    kometa_ipc::json_kv_str(synth, true, "action", if uia_buf.len > 0 { uia_buf[..] } else { "click" });
    if has_val {
        kometa_ipc::json_kv_str(synth, true, "value", val_buf[..]);
    }
    synth.push('}');
    guard synth.len <= 512 else { return false; }
    out_cmd.kind = kometa_ipc::DaemonCmdKind.SourceUiAction;
    kometa_ipc::ipc_set_text16(out_cmd.text, out_cmd.text_len, synth[..]);
    return true;
}

fn hub_begin_source_config_save(
    c:               HubConn&,
    id:              const u8[:],
    body:            const u8[:],
    close_after:     bool,
    consumed:        i64,
    next_cfg_req_id: u64&,
) -> bool {
    guard kometa_ipc::is_valid_plugin_id(id) && body.len > 0 && body.len <= 4096 else {
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false,\"message\":\"invalid source config\"}", true);
        return false;
    }
    next_cfg_req_id += 1;
    let rid = next_cfg_req_id;
    var msg = kometa_ipc::DaemonSourceConfigSaveMsg { req_id: rid, .. };
    kometa_ipc::ipc_set_text8(msg.id, msg.id_len, id);
    kometa_ipc::ipc_set_text16(msg.json, msg.len, body);
    guard qput(msg) else {
        let _ = hub_send_http(c.fd, 503, "application/json", "{\"ok\":false,\"message\":\"queue full\"}", true);
        return false;
    }
    c.pending_cfg_req_id = rid;
    c.pending_cfg_close = close_after;
    c.pending_cfg_start_ms = max(0, clock_ns() / 1_000_000);
    hub_compact_rx(c, consumed);
    return true;
}

struct HubViews {
    bound_port:     u16         = 0,
    api_token:      const u8[:] = "",
    plugin_token:   const u8[:] = "",
    state_json:     const u8[:] = "",
    presets_json:   const u8[:] = "",
    apo_text:       const u8[:] = "",
    queue_json:     const u8[:] = "",
    playlists_json: const u8[:] = "",
    sources_json:   const u8[:] = "",
    devices_json:   const u8[:] = "",
}

fn hub_send_json_ok(c: HubConn&, close_after: bool, consumed: i64, body: const u8[:] = "{\"ok\":true}") -> bool {
    let ok = hub_send_http(c.fd, 200, "application/json", body, close_after);
    hub_compact_rx(c, consumed);
    return ok && !close_after;
}

fn hub_handle_post_route(
    c:               HubConn&,
    path:            const u8[:],
    head:            const u8[:],
    body:            const u8[:],
    close_after:     bool,
    consumed:        i64,
    v:               const HubViews&,
    next_cfg_req_id: u64&,
) -> bool {
    guard hub_check_api_token(head, v.api_token) else {
        let _ = hub_send_http(c.fd, 401, "application/json", "{\"ok\":false,\"error\":\"unauthorized\"}", true);
        return false;
    }
    if path == kometa_ipc::API_ROUTE_EQ_APO {
        guard hub_check_apo_content_type(head) else {
            let _ = hub_send_http(c.fd, 415, "application/json", "{\"ok\":false,\"error\":\"unsupported media type\"}", true);
            return false;
        }
        var up = kometa_ipc::DaemonApoUpload { reset: true, .. };
        if body.len <= 4096 {
            kometa_ipc::ipc_set_text16(up.data, up.len, body);
            if qput(up) {
                return hub_send_json_ok(c, close_after, consumed);
            }
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }

    let req_ct = v.api_token.len > 0 && !(path == "/api/v1/sources/stop" && body.len == 0);
    guard hub_check_json_content_type(head, req_ct) else {
        let _ = hub_send_http(c.fd, 415, "application/json", "{\"ok\":false,\"error\":\"unsupported media type\"}", true);
        return false;
    }
    if path == kometa_ipc::API_ROUTE_CMD {
        var cmd = kometa_ipc::DaemonCmd { .. };
        if kometa_ipc::cmd_from_json(body, cmd) && qput(cmd) {
            return hub_send_json_ok(c, close_after, consumed);
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }
    if path == kometa_ipc::API_ROUTE_PRESETS {
        var pcmd = kometa_ipc::DaemonCmd { .. };
        if hub_parse_preset_post(body, pcmd) && qput(pcmd) {
            return hub_send_json_ok(c, close_after, consumed);
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }
    if path == kometa_ipc::API_ROUTE_PLAYLISTS {
        var plcmd = kometa_ipc::DaemonCmd { .. };
        if hub_parse_playlist_post(body, plcmd) && qput(plcmd) {
            return hub_send_json_ok(c, close_after, consumed);
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }
    if path == "/api/v1/sources/stop" {
        if qput(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SourceDeactivate, .. }) {
            return hub_send_json_ok(c, close_after, consumed);
        }
        let _ = hub_send_http(c.fd, 503, "application/json", "{\"ok\":false}", true);
        return false;
    }
    if path == kometa_ipc::API_ROUTE_SOURCES_CFG {
        var id_buf: u8[>..] = [];
        if hub_extract_json_str(body, "id", id_buf) {
            return hub_begin_source_config_save(c, id_buf[..], body, close_after, consumed, next_cfg_req_id);
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false,\"message\":\"missing source id\"}", true);
        return false;
    }
    let cfg_id, is_cfg_sub = hub_extract_source_subpath(path, "/config");
    if is_cfg_sub {
        return hub_begin_source_config_save(c, cfg_id, body, close_after, consumed, next_cfg_req_id);
    }
    let act_id, is_act_sub = hub_extract_source_subpath(path, "/action");
    if is_act_sub {
        var scmd = kometa_ipc::DaemonCmd { .. };
        if hub_parse_source_action_post(act_id, body, scmd) && qput(scmd) {
            return hub_send_json_ok(c, close_after, consumed);
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }
    let _ = hub_send_http(c.fd, 404, "text/plain", "not found", true);
    return false;
}

fn hub_handle_http_turn(
    c:               HubConn&,
    v:               const HubViews&,
    plugin_ui_json:  const u8[:],
    next_cfg_req_id: u64&,
) -> bool {
    let req, pst = hub_parse_http_req(c.rx_buf[..c.rx_len]);
    if pst == 0 { return true; }
    guard pst == 1 && req.consumed > 0 else {
        let _ = hub_send_http(c.fd, 400, "text/plain", "bad request", true);
        return false;
    }
    let method = req.method;
    let path = req.path;
    let head = req.head;
    let body = req.body;
    let close_after = req.close_after;
    let consumed = req.consumed;

    guard hub_check_loopback_csrf(head, v.bound_port) else {
        let _ = hub_send_http(c.fd, 403, "application/json", "{\"ok\":false,\"error\":\"forbidden\"}", true);
        return false;
    }

    if path == kometa_ipc::API_ROUTE_WS && method == "GET" {
        let ok_ws = hub_handle_ws_upgrade(c, head, v.state_json, plugin_ui_json, v.api_token);
        hub_compact_rx(c, consumed);
        return ok_ws;
    }
    if path == kometa_ipc::API_ROUTE_PLUGIN_WS && method == "GET" {
        let ok_pws = hub_handle_plugin_ws_upgrade(c, head, v.plugin_token);
        hub_compact_rx(c, consumed);
        return ok_pws;
    }
    if method == "POST" {
        return hub_handle_post_route(c, path, head, body, close_after, consumed, v, next_cfg_req_id);
    }
    if method != "GET" {
        let _ = hub_send_http(c.fd, 405, "text/plain", "method not allowed", true);
        return false;
    }
    if path == kometa_ipc::API_ROUTE_STATE {
        let out_b = if v.state_json.len > 0 { v.state_json } else { "{}" };
        return hub_send_json_ok(c, close_after, consumed, out_b);
    }
    if path == kometa_ipc::API_ROUTE_PRESETS {
        let out_b = if v.presets_json.len > 0 { v.presets_json } else { "{\"presets\":[]}" };
        return hub_send_json_ok(c, close_after, consumed, out_b);
    }
    if path == kometa_ipc::API_ROUTE_EQ_APO {
        let ok = hub_send_http(c.fd, 200, "text/plain; charset=utf-8", v.apo_text, close_after);
        hub_compact_rx(c, consumed);
        return ok && !close_after;
    }
    if path == kometa_ipc::API_ROUTE_QUEUE {
        let out_b = if v.queue_json.len > 0 { v.queue_json } else { "{\"rev\":0,\"cursor\":-1,\"total\":0,\"items\":[]}" };
        return hub_send_json_ok(c, close_after, consumed, out_b);
    }
    if path == kometa_ipc::API_ROUTE_PLAYLISTS {
        let out_b = if v.playlists_json.len > 0 { v.playlists_json } else { "{\"rev\":0,\"active\":\"\",\"playlists\":[]}" };
        return hub_send_json_ok(c, close_after, consumed, out_b);
    }
    if path == kometa_ipc::API_ROUTE_SOURCES {
        let out_b = if v.sources_json.len > 0 { v.sources_json } else { "{\"rev\":0,\"active\":\"\",\"sources\":[]}" };
        return hub_send_json_ok(c, close_after, consumed, out_b);
    }
    if path == "/api/v1/devices" || path == kometa_ipc::API_ROUTE_AUDIO_DEVS {
        let out_b = if v.devices_json.len > 0 {
            v.devices_json
        } else {
            "{\"rev\":0,\"selected_output_id\":\"\",\"resolved_output_id\":\"\",\"fallback_used\":false,\"output_devices\":[],\"capture_devices\":[]}"
        };
        return hub_send_json_ok(c, close_after, consumed, out_b);
    }
    let _ = hub_send_http(c.fd, 404, "text/plain", "not found", true);
    return false;
}

fn hub_handle_ws_turn(
    c:              HubConn&,
    v:              const HubViews&,
    plugin_ui_json: const u8[:],
    sub_changed:    bool&,
) -> bool {
    loop {
        if c.rx_len < 2 { return true; }
        let hdr, ok_h = rt::parse_ws_frame_header(c.rx_buf[..c.rx_len]);
        if !ok_h {
            if c.rx_len < 14 { return true; }
            return false;
        }
        let total = hdr.header_len + (hdr.payload_len as! i64);
        guard hdr.payload_len <= 8192 && total <= HUB_RX_CAP else { return false; }
        if c.rx_len < total { return true; }

        let hlen = hdr.header_len as i64;
        let plen = hdr.payload_len as! i64;
        if hdr.masked && plen > 0 {
            rt::mask_websocket_payload(c.rx_buf[hlen..total], hdr.mask_key);
        }
        let payload = c.rx_buf[hlen..total];

        if hdr.opcode == rfc::WS_OPCODE_CLOSE {
            var reply: u8[..256] = [];
            let no_mask: u8[4] = [0; 4];
            rt::encode_ws_frame(reply, rfc::WS_OPCODE_CLOSE, payload[..min(plen, 125)], false, no_mask, true);
            let _ = hub_send_all(c.fd, reply[..]);
            return false;
        }
        if hdr.opcode == rfc::WS_OPCODE_PING {
            var reply: u8[..256] = [];
            let no_mask: u8[4] = [0; 4];
            rt::encode_ws_frame(reply, rfc::WS_OPCODE_PONG, payload[..min(plen, 125)], false, no_mask, true);
            guard hub_send_all(c.fd, reply[..]) else { return false; }
        } else if hdr.opcode == rfc::WS_OPCODE_TEXT {
            if payload == "sub:vis" {
                if !c.sub_vis { c.sub_vis = true; sub_changed = true; }
            } else if payload == "unsub:vis" {
                if c.sub_vis { c.sub_vis = false; sub_changed = true; }
            } else if payload == "sub:state" {
                c.sub_state = true;
            } else if payload == "unsub:state" {
                c.sub_state = false;
            } else if payload == "sub:plugin_ui" {
                c.sub_plugin_ui = true;
                if plugin_ui_json.len > 0 && plugin_ui_json.len + 14 <= 65536 {
                    var reply: u8[..65536] = [];
                    let no_mask: u8[4] = [0; 4];
                    rt::encode_ws_frame(reply, rfc::WS_OPCODE_TEXT, plugin_ui_json, false, no_mask, true);
                    let _ = hub_send_all(c.fd, reply[..]);
                }
            } else if payload == "unsub:plugin_ui" {
                c.sub_plugin_ui = false;
            } else {
                var authed = c.ws_authed || v.api_token.len == 0;
                if !authed {
                    var tok_buf: u8[>..] = [];
                    if hub_extract_json_str(payload, "token", tok_buf) {
                        authed = hub_const_time_eq(tok_buf[..], v.api_token);
                    }
                }
                if !authed {
                    var err_frame: u8[..256] = [];
                    let no_mask: u8[4] = [0; 4];
                    rt::encode_ws_frame(err_frame, rfc::WS_OPCODE_TEXT, "{\"ok\":false,\"error\":\"unauthorized\"}", false, no_mask, true);
                    let _ = hub_send_all(c.fd, err_frame[..]);
                } else {
                    var wcmd = kometa_ipc::DaemonCmd { .. };
                    if kometa_ipc::cmd_from_json(payload, wcmd) {
                        let _ = qput(wcmd);
                    }
                }
            }
        }
        hub_compact_rx(c, total);
    }
}

fn hub_handle_plugin_ws_turn(
    c:              HubConn&,
    ui_tree_tmp:    kometa_ipc::UiTree&,
    ui_msg_tmp:     kometa_ipc::PluginUiTreeJson&,
    last_plugin_ui: u8[>..]&,
    ui_dirty:       bool&,
) -> bool {
    loop {
        if c.rx_len < 2 { return true; }
        let hdr, ok_h = rt::parse_ws_frame_header(c.rx_buf[..c.rx_len]);
        if !ok_h {
            if c.rx_len < 14 { return true; }
            return false;
        }
        let total = hdr.header_len + (hdr.payload_len as! i64);
        guard hdr.payload_len <= 16384 && total <= HUB_RX_CAP else { return false; }
        if c.rx_len < total { return true; }

        let hlen = hdr.header_len as i64;
        let plen = hdr.payload_len as! i64;
        if hdr.masked && plen > 0 {
            rt::mask_websocket_payload(c.rx_buf[hlen..total], hdr.mask_key);
        }
        let payload = c.rx_buf[hlen..total];

        if hdr.opcode == rfc::WS_OPCODE_CLOSE {
            var reply: u8[..256] = [];
            let no_mask: u8[4] = [0; 4];
            rt::encode_ws_frame(reply, rfc::WS_OPCODE_CLOSE, payload[..min(plen, 125)], false, no_mask, true);
            let _ = hub_send_all(c.fd, reply[..]);
            return false;
        }
        if hdr.opcode == rfc::WS_OPCODE_PING {
            var reply: u8[..256] = [];
            let no_mask: u8[4] = [0; 4];
            rt::encode_ws_frame(reply, rfc::WS_OPCODE_PONG, payload[..min(plen, 125)], false, no_mask, true);
            guard hub_send_all(c.fd, reply[..]) else { return false; }
        } else if hdr.opcode == rfc::WS_OPCODE_TEXT {
            let pkind = kometa_ipc::plugin_ws_msg_type(payload);
            if pkind == kometa_ipc::PluginWsMsgKind.PluginHello {
                var hello = kometa_ipc::PluginHelloMsg { .. };
                if kometa_ipc::plugin_hello_from_json(payload, hello) {
                    let hid = kometa_ipc::ipc_text(hello.id, hello.id_len);
                    if kometa_ipc::is_valid_plugin_id(hid) {
                        kometa_ipc::ipc_set_text8(c.plugin_id, c.plugin_id_len, hid);
                        let _ = qput(hello);
                    }
                }
            } else if pkind == kometa_ipc::PluginWsMsgKind.PluginState {
                var st = kometa_ipc::PluginStateMsg { .. };
                if kometa_ipc::plugin_state_from_json(payload, st) {
                    if st.id_len == 0 && c.plugin_id_len > 0 {
                        kometa_ipc::ipc_set_text8(st.id, st.id_len, kometa_ipc::ipc_text(c.plugin_id, c.plugin_id_len));
                    }
                    if st.recv_mono_ms == 0 {
                        st.recv_mono_ms = max(0, clock_ns() / 1_000_000) as! u64;
                    }
                    let _ = qput(st);
                }
            } else if pkind == kometa_ipc::PluginWsMsgKind.PluginQueue {
                var pq = kometa_ipc::PluginQueueMsg { .. };
                if kometa_ipc::plugin_queue_from_json(payload, pq) {
                    if pq.id_len == 0 && c.plugin_id_len > 0 {
                        kometa_ipc::ipc_set_text8(pq.id, pq.id_len, kometa_ipc::ipc_text(c.plugin_id, c.plugin_id_len));
                    }
                    let _ = qput(pq);
                }
            } else if pkind == kometa_ipc::PluginWsMsgKind.PluginError {
                var pe = kometa_ipc::PluginErrorMsg { .. };
                if kometa_ipc::plugin_error_from_json(payload, pe) {
                    if pe.id_len == 0 && c.plugin_id_len > 0 {
                        kometa_ipc::ipc_set_text8(pe.id, pe.id_len, kometa_ipc::ipc_text(c.plugin_id, c.plugin_id_len));
                    }
                    let _ = qput(pe);
                }
            } else if pkind == kometa_ipc::PluginWsMsgKind.PluginUi {
                if kometa_ipc::plugin_ui_to_msg(payload, ui_msg_tmp, ui_tree_tmp) {
                    last_plugin_ui.clear();
                    last_plugin_ui.append(kometa_ipc::ipc_text(ui_msg_tmp.data, ui_msg_tmp.len));
                    ui_dirty = true;
                }
            }
        }
        hub_compact_rx(c, total);
    }
}

fn hub_pump_conn(
    c:               HubConn&,
    v:               const HubViews&,
    next_cfg_req_id: u64&,
    ui_tree_tmp:     kometa_ipc::UiTree&,
    ui_msg_tmp:      kometa_ipc::PluginUiTreeJson&,
    last_plugin_ui:  u8[>..]&,
    ui_dirty:        bool&,
    plugin_dropped:  bool&,
    sub_changed:     bool&,
) {
    guard c.kind != HubConnKind.Free && c.fd > 0 else { return; }
    if c.kind == HubConnKind.Http && c.pending_cfg_req_id != 0 {
        let now_ms = max(0, clock_ns() / 1_000_000);
        if now_ms - c.pending_cfg_start_ms >= HUB_CFG_WAIT_MS {
            let _ = hub_send_http(c.fd, 504, "application/json", "{\"ok\":false,\"message\":\"config save timeout\"}", true);
            hub_close_conn(c);
        }
        return;
    }
    for _ in 4 {
        let room = HUB_RX_CAP - c.rx_len;
        if room <= 0 {
            if c.sub_vis { sub_changed = true; }
            if c.kind == HubConnKind.PluginWs {
                hub_close_plugin_conn(c, true, "plugin rx overflow");
                plugin_dropped = true;
            } else {
                hub_close_conn(c);
            }
            return;
        }
        let n = net::tcp_recv_nonblocking_slice(c.fd, c.rx_buf[c.rx_len..HUB_RX_CAP]);
        if n == -2 { break; }
        if n <= 0 {
            if c.sub_vis { sub_changed = true; }
            if c.kind == HubConnKind.PluginWs {
                hub_close_plugin_conn(c, true, "plugin websocket disconnected");
                plugin_dropped = true;
            } else {
                hub_close_conn(c);
            }
            return;
        }
        c.rx_len += n;
        let alive = if c.kind == HubConnKind.Http {
            hub_handle_http_turn(c, v, last_plugin_ui[..], next_cfg_req_id)
        } else if c.kind == HubConnKind.Ws {
            hub_handle_ws_turn(c, v, last_plugin_ui[..], sub_changed)
        } else {
            hub_handle_plugin_ws_turn(c, ui_tree_tmp, ui_msg_tmp, last_plugin_ui, ui_dirty)
        };
        if !alive {
            if c.sub_vis { sub_changed = true; }
            if c.kind == HubConnKind.PluginWs {
                hub_close_plugin_conn(c, true, "plugin websocket closed");
                plugin_dropped = true;
            } else {
                hub_close_conn(c);
            }
            return;
        }
    }
}

fn hub_finish_pending_cfg(conns: HubConn[HUB_MAX_CONNS]&, ack: const kometa_ipc::DaemonSourceConfigAck&) {
    var body: u8[>..] = [];
    body.push('{');
    kometa_ipc::json_kv_bool(body, false, "ok", ack.ok);
    kometa_ipc::json_kv_str(body, true, "id", kometa_ipc::ipc_text(ack.id, ack.id_len));
    kometa_ipc::json_kv_str(body, true, "message", kometa_ipc::ipc_text(ack.message, ack.msg_len));
    body.push('}');
    for i in HUB_MAX_CONNS {
        if conns[i].kind != HubConnKind.Http || conns[i].pending_cfg_req_id != ack.req_id { continue; }
        let close_conn = conns[i].pending_cfg_close;
        let st: u16 = if ack.status >= 100 && ack.status <= 599 { ack.status } else if ack.ok { 200 } else { 400 };
        let ok_send = hub_send_http(conns[i].fd, st, "application/json", body[..], close_conn);
        conns[i].pending_cfg_req_id = 0;
        conns[i].pending_cfg_close = false;
        conns[i].pending_cfg_start_ms = 0;
        if !ok_send || close_conn {
            hub_close_conn(conns[i]);
        }
        return;
    }
}

fn hub_dispatch_plugin_outbound(
    conns:          HubConn[HUB_MAX_CONNS]&,
    out:            const kometa_ipc::PluginHostOutboundMsg&,
    last_plugin_ui: u8[>..]&,
) {
    let target_id = kometa_ipc::ipc_text(out.id, out.id_len);
    let payload = kometa_ipc::ipc_text(out.data, out.len);
    if out.is_close {
        last_plugin_ui.clear();
    }
    var ws_frame: u8[..8192] = [];
    if payload.len > 0 && payload.len + 14 <= 8192 {
        let no_mask: u8[4] = [0; 4];
        rt::encode_ws_frame(ws_frame, rfc::WS_OPCODE_TEXT, payload, false, no_mask, true);
    }
    for i in HUB_MAX_CONNS {
        if conns[i].kind != HubConnKind.PluginWs { continue; }
        let cid = kometa_ipc::ipc_text(conns[i].plugin_id, conns[i].plugin_id_len);
        if target_id.len > 0 && cid.len > 0 && cid != target_id { continue; }
        var sent_ok = true;
        if ws_frame.len > 0 {
            sent_ok = hub_send_all(conns[i].fd, ws_frame[..]);
        }
        if out.is_close {
            if sent_ok {
                var close_frame: u8[..64] = [];
                let no_mask: u8[4] = [0; 4];
                rt::encode_ws_frame(close_frame, rfc::WS_OPCODE_CLOSE, "", false, no_mask, true);
                let _ = hub_send_all(conns[i].fd, close_frame[..]);
            }
            hub_close_conn(conns[i]);
        } else if !sent_ok {
            hub_close_plugin_conn(conns[i], true, "plugin websocket write failed");
        }
    }
}

fn hub_drain_text_sidecars(
    presets_json:   u8[>..]&,
    apo_text:       u8[>..]&,
    queue_json:     u8[>..]&,
    playlists_json: u8[>..]&,
    sources_json:   u8[>..]&,
    devices_json:   u8[>..]&,
) {
    var got_pres = false;
    var plist = kometa_ipc::DaemonPresetList { .. };
    loop {
        let p, ok_p = qpoll<kometa_ipc::DaemonPresetList>();
        if !ok_p { break; }
        plist = p;
        got_pres = true;
    }
    if got_pres { kometa_ipc::presets_to_json(plist, presets_json); }

    loop {
        let a, ok_a = qpoll<kometa_ipc::DaemonApoText>();
        if !ok_a { break; }
        apo_text.clear();
        apo_text.append(kometa_ipc::ipc_text(a.data, a.len));
    }

    var got_qt = false;
    var qtxt = kometa_ipc::DaemonQueueText { .. };
    loop {
        let qt, ok_qt = qpoll<kometa_ipc::DaemonQueueText>();
        if !ok_qt { break; }
        qtxt = qt;
        got_qt = true;
    }
    if got_qt {
        queue_json.clear();
        queue_json.append(kometa_ipc::ipc_text(qtxt.data, qtxt.len));
    }

    var got_pl = false;
    var pllist = kometa_ipc::DaemonPlaylistList { .. };
    loop {
        let pl, ok_pl = qpoll<kometa_ipc::DaemonPlaylistList>();
        if !ok_pl { break; }
        pllist = pl;
        got_pl = true;
    }
    if got_pl { kometa_ipc::playlists_to_json(pllist, playlists_json); }

    var got_sl = false;
    var slist = kometa_ipc::DaemonSourcesListJson { .. };
    loop {
        let sl, ok_sl = qpoll<kometa_ipc::DaemonSourcesListJson>();
        if !ok_sl { break; }
        slist = sl;
        got_sl = true;
    }
    if got_sl {
        sources_json.clear();
        sources_json.append(kometa_ipc::ipc_text(slist.data, slist.len));
    }

    var got_dl = false;
    var dlist = kometa_ipc::DaemonAudioDevicesJson { .. };
    loop {
        let dl, ok_dl = qpoll<kometa_ipc::DaemonAudioDevicesJson>();
        if !ok_dl { break; }
        dlist = dl;
        got_dl = true;
    }
    if got_dl {
        devices_json.clear();
        devices_json.append(kometa_ipc::ipc_text(dlist.data, dlist.len));
    }
}

// Thread actor running non-blocking HTTP/1.1 + WebSocket hub on `127.0.0.1:<args.port>`.
thread_fn hub_worker(args: HubArgs) {
    if !net::tcp_init() {
        let _ = qput(kometa_ipc::HubMetaMsg { vis_subscribers: 0, port: 0, ready: false });
        return;
    }
    let lfd = net::tcp_listen(HUB_LOOP_HOST, args.port, 64);
    if lfd <= 0 {
        let _ = qput(kometa_ipc::HubMetaMsg { vis_subscribers: 0, port: 0, ready: false });
        return;
    }
    defer net::tcp_close(lfd);

    let bound_port = net::tcp_getsockname_port(lfd);
    let _ = net::tcp_set_nonblocking(lfd, true);
    qlimit<kometa_ipc::DaemonVisPacket>(4);
    qlimit<kometa_ipc::HubMetaMsg>(8);
    qlimit<kometa_ipc::DaemonQueueText>(4);
    qlimit<kometa_ipc::DaemonPlaylistList>(4);
    qlimit<kometa_ipc::DaemonSourcesListJson>(4);
    qlimit<kometa_ipc::DaemonAudioDevicesJson>(4);

    var conns:          HubConn[HUB_MAX_CONNS] = [HubConn { .. }; HUB_MAX_CONNS];
    var state_json:     u8[>..]                = [];
    var presets_json:   u8[>..]                = [];
    var apo_text:       u8[>..]                = [];
    var queue_json:     u8[>..]                = [];
    var playlists_json: u8[>..]                = [];
    var sources_json:   u8[>..]                = [];
    var devices_json:   u8[>..]                = [];
    var last_plugin_ui: u8[>..]                = [];
    var vis_raw:        u8[>..]                = [];
    var ui_tree_tmp = kometa_ipc::UiTree { .. };
    var ui_msg_tmp = kometa_ipc::PluginUiTreeJson { .. };
    var last_vis_subs:   i32 = -1;
    var next_cfg_req_id: u64 = 0;
    let api_tok = kometa_ipc::ipc_text(args.api_token, args.api_token_len);
    let plug_tok = kometa_ipc::ipc_text(args.plugin_token, args.plugin_token_len);

    presets_json.append("{\"presets\":[]}");
    queue_json.append("{\"rev\":0,\"cursor\":-1,\"total\":0,\"items\":[]}");
    playlists_json.append("{\"rev\":0,\"active\":\"\",\"playlists\":[]}");
    sources_json.append("{\"rev\":0,\"active\":\"\",\"sources\":[]}");
    devices_json.append("{\"rev\":0,\"selected_output_id\":\"\",\"resolved_output_id\":\"\",\"fallback_used\":false,\"output_devices\":[],\"capture_devices\":[]}");
    let _ = qput(kometa_ipc::HubMetaMsg { vis_subscribers: 0, port: bound_port, ready: true });
    defer {
        for i in HUB_MAX_CONNS { hub_close_conn(conns[i]); }
    };

    loop {
        if net::shutdown_requested() { break; }
        let _, stop_req = qpoll<kometa_ipc::HubStopMsg>();
        if stop_req { break; }

        for _ in 8 {
            let cfd = net::tcp_accept_nonblocking(lfd);
            if cfd <= 0 { break; }
            let _ = net::tcp_set_nonblocking(cfd, true);
            let _ = net::tcp_set_nodelay(cfd, true);
            var placed = false;
            for i in HUB_MAX_CONNS {
                if conns[i].kind == HubConnKind.Free {
                    conns[i] = HubConn { kind: HubConnKind.Http, fd: cfd, .. };
                    placed = true;
                    break;
                }
            }
            if !placed { net::tcp_close(cfd); }
        }

        var sub_changed = false;
        var got_snap = false;
        var snap = kometa_ipc::DaemonStateSnapshot { .. };
        loop {
            let s, ok_s = qpoll<kometa_ipc::DaemonStateSnapshot>();
            if !ok_s { break; }
            snap = s;
            got_snap = true;
        }
        if got_snap {
            if !snap.ext_active { last_plugin_ui.clear(); }
            let _ = kometa_ipc::snapshot_to_json(snap, state_json);
            if state_json.len > 0 {
                hub_broadcast_ws(conns, HubTopic.State, state_json[..], sub_changed);
            }
        }

        hub_drain_text_sidecars(presets_json, apo_text, queue_json, playlists_json, sources_json, devices_json);
        loop {
            let ack, ok_ack = qpoll<kometa_ipc::DaemonSourceConfigAck>();
            if !ok_ack { break; }
            hub_finish_pending_cfg(conns, ack);
        }
        loop {
            let pout, ok_po = qpoll<kometa_ipc::PluginHostOutboundMsg>();
            if !ok_po { break; }
            hub_dispatch_plugin_outbound(conns, pout, last_plugin_ui);
        }

        for i in HUB_MAX_CONNS {
            let views = HubViews {
                bound_port:     bound_port,
                api_token:      api_tok,
                plugin_token:   plug_tok,
                state_json:     state_json[..],
                presets_json:   presets_json[..],
                apo_text:       apo_text[..],
                queue_json:     queue_json[..],
                playlists_json: playlists_json[..],
                sources_json:   sources_json[..],
                devices_json:   devices_json[..],
            };
            var ui_dirty = false;
            var plugin_dropped = false;
            hub_pump_conn(
                conns[i], views, next_cfg_req_id, ui_tree_tmp, ui_msg_tmp,
                last_plugin_ui, ui_dirty, plugin_dropped, sub_changed,
            );
            if plugin_dropped { last_plugin_ui.clear(); }
            if ui_dirty && last_plugin_ui.len > 0 {
                hub_broadcast_ws(conns, HubTopic.PluginUi, last_plugin_ui[..], sub_changed);
            }
        }

        var vis_pkt = kometa_ipc::DaemonVisPacket { .. };
        var got_vis = false;
        loop {
            let vp, ok_v = qpoll<kometa_ipc::DaemonVisPacket>();
            if !ok_v { break; }
            vis_pkt = vp;
            got_vis = true;
        }
        var vis_subs = hub_count_vis_subs(conns);
        if got_vis && vis_subs > 0 && kometa_ipc::vis_encode(vis_pkt, vis_raw) && vis_raw.len > 0 {
            hub_broadcast_ws(conns, HubTopic.Vis, vis_raw[..], sub_changed);
            if sub_changed { vis_subs = hub_count_vis_subs(conns); }
        }
        if sub_changed || vis_subs != last_vis_subs {
            last_vis_subs = vis_subs;
            let _ = qput(kometa_ipc::HubMetaMsg { vis_subscribers: vis_subs, port: bound_port, ready: true });
        }
        sleep_ms(3);
    }
}
