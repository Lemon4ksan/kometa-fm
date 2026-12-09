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
namespace net = wing_net;
namespace rt = wing_realtime;
namespace rfc = wing_rfc;

const HUB_MAX_CONNS: i64         = 16;
const HUB_RX_CAP:    i64         = 16384;
const HUB_LOOP_HOST: const u8[:] = "127.0.0.1";

// Configuration passed to `thread_spawn(hub_worker, args)`.
struct HubArgs {
    port: u16 = 0,
}

enum HubConnKind {
    Free,
    Http,
    Ws,
}

struct HubConn {
    kind:      HubConnKind    = HubConnKind.Free,
    fd:        i64            = -1,
    sub_state: bool           = false,
    sub_vis:   bool           = false,
    rx_buf:    u8[HUB_RX_CAP] = [0; HUB_RX_CAP],
    rx_len:    i64            = 0,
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
    let reason = if status == 200 {
        "OK"
    } else if status == 400 {
        "Bad Request"
    } else if status == 404 {
        "Not Found"
    } else {
        "Error"
    };
    var hdr: u8[..1024] = [];
    let status_i:   i64 = status;
    let body_len_i: i64 = body.len;
    let _ = hdr.try_append("HTTP/1.1 ");
    var num_buf: u8[>..] = [];
    format(num_buf, status_i);
    let _ = hdr.try_append(num_buf[..]);
    let _ = hdr.try_append(" ");
    let _ = hdr.try_append(reason);
    let _ = hdr.try_append("\r\nContent-Type: ");
    let _ = hdr.try_append(content_type);
    let _ = hdr.try_append("\r\nContent-Length: ");
    num_buf.clear();
    format(num_buf, body_len_i);
    let _ = hdr.try_append(num_buf[..]);
    let _ = hdr.try_append(if close_conn { "\r\nConnection: close\r\n\r\n" } else { "\r\nConnection: keep-alive\r\n\r\n" });
    guard hub_send_all(fd, hdr[..]) else { return false; }
    if body.len > 0 {
        return hub_send_all(fd, body);
    }
    return true;
}

fn hub_close_conn(c: HubConn&) {
    if c.fd > 0 {
        net::tcp_close(c.fd);
    }
    c.kind = HubConnKind.Free;
    c.fd = -1;
    c.sub_state = false;
    c.sub_vis = false;
    c.rx_len = 0;
}

enum HubTopic {
    State,
    Vis,
}

fn hub_broadcast_ws(
    conns:       HubConn[HUB_MAX_CONNS]&,
    topic:       HubTopic,
    payload:     const u8[:],
    sub_changed: bool&,
) {
    guard payload.len > 0 && payload.len + 14 <= 65536 else { return; }
    let opcode = if topic == HubTopic.State { rfc::WS_OPCODE_TEXT } else { rfc::WS_OPCODE_BINARY };
    var ws_frame: u8[..65536] = [];
    let no_mask: u8[4] = [0; 4];
    rt::encode_ws_frame(ws_frame, opcode, payload, false, no_mask, true);
    for i in HUB_MAX_CONNS {
        if conns[i].kind != HubConnKind.Ws { continue; }
        let want = if topic == HubTopic.State { conns[i].sub_state } else { conns[i].sub_vis };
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

fn hub_handle_ws_upgrade(
    c:          HubConn&,
    head:       const u8[:],
    state_json: const u8[:],
) -> bool {
    let key, kcnt = rt::find_http1_header_counted(head, "Sec-WebSocket-Key");
    let upg, ucnt = rt::find_http1_header_counted(head, "Upgrade");
    guard ucnt >= 1 && core::eq_ascii_fold(upg, "websocket") && kcnt == 1 && rt::is_valid_websocket_key(key) else {
        let _ = hub_send_http(c.fd, 400, "text/plain", "bad websocket upgrade", true);
        return false;
    }

    var accept_key: u8[..64] = [];
    rt::compute_websocket_accept(key, accept_key);
    var resp: u8[..512] = [];
    let _ = resp.try_append("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ");
    let _ = resp.try_append(accept_key[..]);
    let _ = resp.try_append("\r\n\r\n");
    guard hub_send_all(c.fd, resp[..]) else { return false; }

    c.kind = HubConnKind.Ws;
    c.sub_state = true;
    c.sub_vis = false;

    // Send initial state snapshot immediately on connect if already available.
    if state_json.len > 0 && state_json.len + 14 <= 65536 {
        var ws_frame: u8[..65536] = [];
        let no_mask: u8[4] = [0; 4];
        rt::encode_ws_frame(ws_frame, rfc::WS_OPCODE_TEXT, state_json, false, no_mask, true);
        if !hub_send_all(c.fd, ws_frame[..]) { return false; }
    }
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

    var clen: i64 = 0;
    let cl_val, cl_cnt = rt::find_http1_header_counted(head, "Content-Length");
    if cl_cnt >= 1 && cl_val.len > 0 {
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

fn hub_handle_http_turn(
    c:              HubConn&,
    state_json:     const u8[:],
    presets_json:   const u8[:],
    apo_text:       const u8[:],
    queue_json:     const u8[:],
    playlists_json: const u8[:],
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

    if path == kometa_ipc::API_ROUTE_WS && method == "GET" {
        let ok_ws = hub_handle_ws_upgrade(c, head, state_json);
        hub_compact_rx(c, consumed);
        return ok_ws;
    }

    if method == "GET" && path == kometa_ipc::API_ROUTE_STATE {
        let out_b = if state_json.len > 0 { state_json } else { "{}" };
        let ok = hub_send_http(c.fd, 200, "application/json", out_b, close_after);
        hub_compact_rx(c, consumed);
        return ok && !close_after;
    }
    if method == "POST" && path == kometa_ipc::API_ROUTE_CMD {
        var cmd = kometa_ipc::DaemonCmd { .. };
        if kometa_ipc::cmd_from_json(body, cmd) && qput(cmd) {
            let ok = hub_send_http(c.fd, 200, "application/json", "{\"ok\":true}", close_after);
            hub_compact_rx(c, consumed);
            return ok && !close_after;
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }
    if method == "GET" && path == kometa_ipc::API_ROUTE_PRESETS {
        let out_b = if presets_json.len > 0 { presets_json } else { "{\"presets\":[]}" };
        let ok = hub_send_http(c.fd, 200, "application/json", out_b, close_after);
        hub_compact_rx(c, consumed);
        return ok && !close_after;
    }
    if method == "POST" && path == kometa_ipc::API_ROUTE_PRESETS {
        var pcmd = kometa_ipc::DaemonCmd { .. };
        if hub_parse_preset_post(body, pcmd) && qput(pcmd) {
            let ok = hub_send_http(c.fd, 200, "application/json", "{\"ok\":true}", close_after);
            hub_compact_rx(c, consumed);
            return ok && !close_after;
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }
    if method == "GET" && path == kometa_ipc::API_ROUTE_EQ_APO {
        let ok = hub_send_http(c.fd, 200, "text/plain; charset=utf-8", apo_text, close_after);
        hub_compact_rx(c, consumed);
        return ok && !close_after;
    }
    if method == "POST" && path == kometa_ipc::API_ROUTE_EQ_APO {
        var up = kometa_ipc::DaemonApoUpload { reset: true, .. };
        if body.len <= 4096 {
            kometa_ipc::ipc_set_text16(up.data, up.len, body);
            if qput(up) {
                let ok = hub_send_http(c.fd, 200, "application/json", "{\"ok\":true}", close_after);
                hub_compact_rx(c, consumed);
                return ok && !close_after;
            }
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }
    if method == "GET" && path == kometa_ipc::API_ROUTE_QUEUE {
        let out_b = if queue_json.len > 0 { queue_json } else { "{\"rev\":0,\"cursor\":-1,\"total\":0,\"items\":[]}" };
        let ok = hub_send_http(c.fd, 200, "application/json", out_b, close_after);
        hub_compact_rx(c, consumed);
        return ok && !close_after;
    }
    if method == "GET" && path == kometa_ipc::API_ROUTE_PLAYLISTS {
        let out_b = if playlists_json.len > 0 { playlists_json } else { "{\"rev\":0,\"active\":\"\",\"playlists\":[]}" };
        let ok = hub_send_http(c.fd, 200, "application/json", out_b, close_after);
        hub_compact_rx(c, consumed);
        return ok && !close_after;
    }
    if method == "POST" && path == kometa_ipc::API_ROUTE_PLAYLISTS {
        var plcmd = kometa_ipc::DaemonCmd { .. };
        if hub_parse_playlist_post(body, plcmd) && qput(plcmd) {
            let ok = hub_send_http(c.fd, 200, "application/json", "{\"ok\":true}", close_after);
            hub_compact_rx(c, consumed);
            return ok && !close_after;
        }
        let _ = hub_send_http(c.fd, 400, "application/json", "{\"ok\":false}", true);
        return false;
    }
    let _ = hub_send_http(c.fd, 404, "text/plain", "not found", true);
    return false;
}

fn hub_handle_ws_turn(c: HubConn&, sub_changed: bool&) -> bool {
    loop {
        if c.rx_len < 2 { return true; }
        let hdr, ok_h = rt::parse_ws_frame_header(c.rx_buf[..c.rx_len]);
        if !ok_h {
            // Distinguish incomplete frame (< max header + payload) vs malformed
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
                if !c.sub_vis {
                    c.sub_vis = true;
                    sub_changed = true;
                }
            } else if payload == "unsub:vis" {
                if c.sub_vis {
                    c.sub_vis = false;
                    sub_changed = true;
                }
            } else if payload == "sub:state" {
                if !c.sub_state {
                    c.sub_state = true;
                }
            } else if payload == "unsub:state" {
                if c.sub_state {
                    c.sub_state = false;
                }
            } else {
                var wcmd = kometa_ipc::DaemonCmd { .. };
                if kometa_ipc::cmd_from_json(payload, wcmd) {
                    let _ = qput(wcmd);
                }
            }
        }
        hub_compact_rx(c, total);
    }
}

fn hub_pump_conn(
    c:              HubConn&,
    state_json:     const u8[:],
    presets_json:   const u8[:],
    apo_text:       const u8[:],
    queue_json:     const u8[:],
    playlists_json: const u8[:],
    sub_changed:    bool&,
) {
    guard c.kind != HubConnKind.Free && c.fd > 0 else { return; }
    for _ in 4 {
        let room = HUB_RX_CAP - c.rx_len;
        if room <= 0 {
            if c.sub_vis { sub_changed = true; }
            hub_close_conn(c);
            return;
        }
        let n = net::tcp_recv_nonblocking_slice(c.fd, c.rx_buf[c.rx_len..HUB_RX_CAP]);
        if n == -2 { break; }
        if n <= 0 {
            if c.sub_vis { sub_changed = true; }
            hub_close_conn(c);
            return;
        }
        c.rx_len += n;
        let alive = if c.kind == HubConnKind.Http {
            hub_handle_http_turn(c, state_json, presets_json, apo_text, queue_json, playlists_json)
        } else {
            hub_handle_ws_turn(c, sub_changed)
        };
        if !alive {
            if c.sub_vis { sub_changed = true; }
            hub_close_conn(c);
            return;
        }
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

    var conns:          HubConn[HUB_MAX_CONNS] = [HubConn { .. }; HUB_MAX_CONNS];
    var state_json:     u8[>..]                = [];
    var presets_json:   u8[>..]                = [];
    var apo_text:       u8[>..]                = [];
    var queue_json:     u8[>..]                = [];
    var playlists_json: u8[>..]                = [];
    var vis_raw:        u8[>..]                = [];
    var last_vis_subs:  i32                    = -1;
    var qtxt = kometa_ipc::DaemonQueueText { .. };
    var pllist = kometa_ipc::DaemonPlaylistList { .. };

    presets_json.append("{\"presets\":[]}");
    queue_json.append("{\"rev\":0,\"cursor\":-1,\"total\":0,\"items\":[]}");
    playlists_json.append("{\"rev\":0,\"active\":\"\",\"playlists\":[]}");
    let _ = qput(kometa_ipc::HubMetaMsg { vis_subscribers: 0, port: bound_port, ready: true });
    defer {
        for i in HUB_MAX_CONNS {
            hub_close_conn(conns[i]);
        }
    };

    loop {
        if net::shutdown_requested() { break; }
        let _, stop_req = qpoll<kometa_ipc::HubStopMsg>();
        if stop_req { break; }

        // 1. Accept incoming TCP connections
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
            if !placed {
                net::tcp_close(cfd);
            }
        }

        // 2. Drain latest snapshots, presets, and APO text from engine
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
            let _ = kometa_ipc::snapshot_to_json(snap, state_json);
            if state_json.len > 0 {
                hub_broadcast_ws(conns, HubTopic.State, state_json[..], sub_changed);
            }
        }

        var got_pres = false;
        var plist = kometa_ipc::DaemonPresetList { .. };
        loop {
            let p, ok_p = qpoll<kometa_ipc::DaemonPresetList>();
            if !ok_p { break; }
            plist = p;
            got_pres = true;
        }
        if got_pres {
            kometa_ipc::presets_to_json(plist, presets_json);
        }

        loop {
            let a, ok_a = qpoll<kometa_ipc::DaemonApoText>();
            if !ok_a { break; }
            apo_text.clear();
            apo_text.append(kometa_ipc::ipc_text(a.data, a.len));
        }

        var got_qt = false;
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
        loop {
            let pl, ok_pl = qpoll<kometa_ipc::DaemonPlaylistList>();
            if !ok_pl { break; }
            pllist = pl;
            got_pl = true;
        }
        if got_pl {
            kometa_ipc::playlists_to_json(pllist, playlists_json);
        }

        // 3. Drain non-blocking HTTP/WS frames and update subscription counts
        for i in HUB_MAX_CONNS {
            hub_pump_conn(
                conns[i],
                state_json[..],
                presets_json[..],
                apo_text[..],
                queue_json[..],
                playlists_json[..],
                sub_changed,
            );
        }

        // 4. Broadcast latest binary VIS1 frame when vis subscribers > 0
        var vis_pkt = kometa_ipc::DaemonVisPacket { .. };
        var got_vis = false;
        loop {
            let vp, ok_v = qpoll<kometa_ipc::DaemonVisPacket>();
            if !ok_v { break; }
            vis_pkt = vp;
            got_vis = true;
        }
        var vis_subs = hub_count_vis_subs(conns);
        if got_vis && vis_subs > 0 {
            if kometa_ipc::vis_encode(vis_pkt, vis_raw) && vis_raw.len > 0 {
                hub_broadcast_ws(conns, HubTopic.Vis, vis_raw[..], sub_changed);
                if sub_changed {
                    vis_subs = hub_count_vis_subs(conns);
                }
            }
        }

        if sub_changed || vis_subs != last_vis_subs {
            last_vis_subs = vis_subs;
            let _ = qput(kometa_ipc::HubMetaMsg { vis_subscribers: vis_subs, port: bound_port, ready: true });
        }
        sleep_ms(3);
    }
}
