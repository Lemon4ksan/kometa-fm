// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Isolated HTTP/1.1 + WebSocket client actor (`thread_fn tui_ws_worker`) and daemon discovery/spawn.
namespace kometa_tui;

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
namespace wcli = wing_client;
namespace wire = wing_wire;

struct TuiWsArgs {
    port: u16 = 0,
}

struct TuiWsStatusMsg {
    connected: bool = false,
    port:      u16  = 0,
}

struct TuiWsStateMsg {
    snap: kometa_ipc::DaemonStateSnapshot = kometa_ipc::DaemonStateSnapshot { .. },
}

struct TuiWsVisMsg {
    vis: kometa_ipc::DaemonVisPacket = kometa_ipc::DaemonVisPacket { .. },
}

struct TuiWsQueueMsg {
    queue: kometa_ipc::DaemonQueueText = kometa_ipc::DaemonQueueText { .. },
}

struct TuiWsPlaylistsMsg {
    playlists: kometa_ipc::DaemonPlaylistList = kometa_ipc::DaemonPlaylistList { .. },
}

struct TuiWsReqMsg {
    cmd: kometa_ipc::DaemonCmd = kometa_ipc::DaemonCmd { .. },
}

struct TuiWsStopMsg {
    stop: bool = true,
}

fn tui_ws_send_req(cmd: const kometa_ipc::DaemonCmd&) -> bool {
    return qput(TuiWsReqMsg { cmd: cmd });
}

fn tui_ws_request_stop() -> bool {
    return qput(TuiWsStopMsg { stop: true });
}

// Executes one loopback HTTP/1.1 request against `127.0.0.1:<port>` via `wing_wire`.
//
// Example:
//   tui_http_request(port, "GET", "/api/v1/presets", "", "", status, body)
//   returns: true, status = 200, body = "{\"presets\":...}"
fn tui_http_request(
    port:         u16,
    method:       const u8[:],
    route:        const u8[:],
    content_type: const u8[:],
    req_body:     const u8[:],
    out_status:   i64&,
    out_body:     u8[>..]&,
) -> bool {
    out_status = 0;
    out_body.clear();
    guard port > 0 else { return false; }
    let fd = net::tcp_connect("127.0.0.1", port, 1500);
    guard fd > 0 else { return false; }
    var stream = wire::H1StreamTransport<net::Transport> {
        io:         net::Transport.Tcp { fd: fd },
        timeout_ms: 1500,
    };
    defer core::stream_close(stream.io);

    let url = str("http://127.0.0.1:", port, route);
    var req = http::new_request(method, url[..]);
    http::set_header(req, "Connection", "close");
    if content_type.len > 0 {
        http::set_header(req, "Content-Type", content_type);
    }
    if req_body.len > 0 {
        http::set_request_body(req, req_body);
    } else if method == "POST" {
        http::set_header(req, "Content-Length", "0");
    }

    var res = http::Response { .. };
    guard wire::send_exchange(stream, req, res) == core::LayerVerdict.Continue else {
        return false;
    }
    out_status = res.status_code;
    if res.body.len > 0 {
        out_body.append(res.body[..]);
    }
    return true;
}

fn tui_http_get_ok(port: u16, route: const u8[:], out_body: u8[>..]&) -> bool {
    var status: i64 = 0;
    return tui_http_request(port, "GET", route, "", "", status, out_body) && status == 200;
}

fn tui_http_post_ok(
    port:         u16,
    route:        const u8[:],
    content_type: const u8[:],
    req_body:     const u8[:],
) -> bool {
    var status: i64     = 0;
    var body:   u8[>..] = [];
    return tui_http_request(port, "POST", route, content_type, req_body, status, body) && status == 200;
}

// Sends `cmd` synchronously via HTTP `POST /api/v1/cmd`.
fn tui_http_post_cmd(port: u16, cmd: const kometa_ipc::DaemonCmd&) -> bool {
    var json_cmd: u8[>..] = [];
    guard kometa_ipc::cmd_to_json(cmd, json_cmd) else { return false; }
    return tui_http_post_ok(port, kometa_ipc::API_ROUTE_CMD, "application/json", json_cmd[..]);
}

// Fetches saved EQ preset names via HTTP `GET /api/v1/presets`.
fn tui_http_get_presets(port: u16, out_list: kometa_ipc::DaemonPresetList&) -> bool {
    var body: u8[>..] = [];
    guard tui_http_get_ok(port, kometa_ipc::API_ROUTE_PRESETS, body) else { return false; }
    return kometa_ipc::presets_from_json(body[..], out_list);
}

// Downloads current Equalizer APO config text via HTTP `GET /api/v1/eq/apo`.
fn tui_http_get_apo(port: u16, out_apo: u8[>..]&) -> bool {
    return tui_http_get_ok(port, kometa_ipc::API_ROUTE_EQ_APO, out_apo);
}

// Uploads raw Equalizer APO `.txt` rules via `POST /api/v1/eq/apo`.
fn tui_http_post_apo(port: u16, apo_txt: const u8[:]) -> bool {
    guard apo_txt.len > 0 && apo_txt.len <= 4096 else { return false; }
    return tui_http_post_ok(port, kometa_ipc::API_ROUTE_EQ_APO, "text/plain", apo_txt);
}

fn tui_parse_queue_rev_json(raw: const u8[:], out_rev: u64&) -> bool {
    out_rev = 0;
    var r = json::reader(raw);
    json::each_member(r) { key =>
        if key == "rev" {
            out_rev = max(0, json::read_int(r)) as! u64;
        } else {
            json::skip(r);
        }
    };
    return json::finish(r);
}

// Fetches full queue JSON snapshot via HTTP `GET /api/v1/queue` (up to `QUEUE_TEXT_CAP` bytes).
fn tui_http_get_queue(port: u16, out_q: kometa_ipc::DaemonQueueText&) -> bool {
    out_q = kometa_ipc::DaemonQueueText { .. };
    var body: u8[>..] = [];
    guard tui_http_get_ok(port, kometa_ipc::API_ROUTE_QUEUE, body) else { return false; }
    guard body.len > 0 && body.len <= kometa_ipc::QUEUE_TEXT_CAP else { return false; }
    var rev: u64 = 0;
    guard tui_parse_queue_rev_json(body[..], rev) else { return false; }
    out_q.rev = rev;
    kometa_ipc::ipc_set_text16(out_q.data, out_q.len, body[..]);
    return true;
}

// Fetches saved playlist names and active playlist via HTTP `GET /api/v1/playlists`.
fn tui_http_get_playlists(port: u16, out_list: kometa_ipc::DaemonPlaylistList&) -> bool {
    var body: u8[>..] = [];
    guard tui_http_get_ok(port, kometa_ipc::API_ROUTE_PLAYLISTS, body) else { return false; }
    return kometa_ipc::playlists_from_json(body[..], out_list);
}

// Sends a playlist CRUD request (`load` | `save` | `new` | `delete`) via HTTP `POST /api/v1/playlists`.
fn tui_http_post_playlist(port: u16, action: const u8[:], name: const u8[:]) -> bool {
    guard action.len > 0 && name.len > 0 && name.len <= 512 else { return false; }
    var json_body: u8[>..] = [];
    json_body.append("{\"action\":");
    json::format_string(json_body, action);
    json_body.append(",\"name\":");
    json::format_string(json_body, name);
    json_body.push('}');
    return tui_http_post_ok(port, kometa_ipc::API_ROUTE_PLAYLISTS, "application/json", json_body[..]);
}
// Marks and reports whether this is the first launch under `<data_dir>`.
fn tui_mark_first_open(override_dir: const u8[:]) -> bool {
    var ddir: u8[>..] = [];
    guard kometa_ipc::resolve_data_dir(override_dir, ddir) else { return false; }
    var marker: u8[>..] = [];
    marker.append(ddir[..]);
    if marker.len > 0 && marker[marker.len - 1] != '/' && marker[marker.len - 1] != '\\' {
        marker.push('/');
    }
    marker.append(".tui_welcomed");
    if file_exists(marker[..]) {
        return false;
    }
    let _ = make_dir(ddir[..]);
    let _ = write_file_atomic(marker[..], "1\n");
    return true;
}

// Resolves live `kometa-d` port or optionally spawns `kometa-d` detached in background.
fn tui_discover_or_spawn(override_dir: const u8[:], port_override: u16, allow_spawn: bool) -> u16, bool {
    if port_override > 0 { return port_override, true; }
    var ddir: u8[>..] = [];
    guard kometa_ipc::resolve_data_dir(override_dir, ddir) else { return 0, false; }
    var pid:  u64 = 0;
    var port: u16 = 0;
    if kometa_ipc::lockfile_read(ddir[..], pid, port) && port > 0 {
        return port, true;
    }
    guard allow_spawn else { return 0, false; }
    let spawned = kometa_ipc::proc_spawn_detached("kometa-d", "--dir", ddir[..])
        || kometa_ipc::proc_spawn_detached("kometa-d.exe", "--dir", ddir[..]);
    guard spawned else { return 0, false; }
    for _ in 25 {
        sleep_ms(100);
        if kometa_ipc::lockfile_read(ddir[..], pid, port) && port > 0 {
            return port, true;
        }
    }
    return 0, false;
}

fn tui_ws_dial(port: u16, conn: rt::WsConn&) -> bool {
    guard port > 0 else { return false; }
    let fd = net::tcp_connect("127.0.0.1", port, 1500);
    guard fd > 0 else { return false; }
    let tr = net::Transport.Tcp { fd: fd };
    let host = str("127.0.0.1:", port);
    guard wcli::complete_ws_upgrade_on_transport(
        tr,
        host[..],
        kometa_ipc::API_ROUTE_WS,
        1500,
        conn,
    ) else {
        return false;
    }
    let _ = rt::ws_send_text(conn, "sub:state");
    let _ = rt::ws_send_text(conn, "sub:vis");
    return true;
}

fn tui_ws_drain_queues() {
    loop { let _, ok = qpoll<TuiWsStopMsg>(); if !ok { break; } }
    loop { let _, ok = qpoll<TuiWsReqMsg>(); if !ok { break; } }
    loop { let _, ok = qpoll<TuiWsStatusMsg>(); if !ok { break; } }
    loop { let _, ok = qpoll<TuiWsStateMsg>(); if !ok { break; } }
    loop { let _, ok = qpoll<TuiWsVisMsg>(); if !ok { break; } }
    loop { let _, ok = qpoll<TuiWsQueueMsg>(); if !ok { break; } }
    loop { let _, ok = qpoll<TuiWsPlaylistsMsg>(); if !ok { break; } }
}

fn tui_ws_sync_queue(port: u16, last_q_rev: u64&, snap_rev: u64) {
    var q = kometa_ipc::DaemonQueueText { .. };
    if tui_http_get_queue(port, q) {
        last_q_rev = if q.rev > 0 { q.rev } else { snap_rev };
        let _ = qput(TuiWsQueueMsg { queue: q });
    }
}

fn tui_ws_sync_playlists(port: u16, last_pl_rev: u64&, snap_rev: u64) {
    var pl = kometa_ipc::DaemonPlaylistList { .. };
    if tui_http_get_playlists(port, pl) {
        last_pl_rev = if pl.rev > 0 { pl.rev } else { snap_rev };
        let _ = qput(TuiWsPlaylistsMsg { playlists: pl });
    }
}

// Background WebSocket + command queue actor pumping `state` JSON and binary `VIS1` frames.
thread_fn tui_ws_worker(args: TuiWsArgs) {
    qlimit<TuiWsVisMsg>(4);
    let _ = net::tcp_init();
    var conn = rt::WsConn { .. };
    var was_open = false;
    var last_q_rev:  u64     = 0;
    var last_pl_rev: u64     = 0;
    var op:          u8      = 0;
    var payload:     u8[>..] = [];

    loop {
        let _, stop_req = qpoll<TuiWsStopMsg>();

        loop {
            let req, has_req = qpoll<TuiWsReqMsg>();
            if !has_req { break; }
            let _ = tui_http_post_cmd(args.port, req.cmd);
        }
        if stop_req { break; }

        if !conn.open {
            if was_open {
                let _ = qput(TuiWsStatusMsg { connected: false, port: args.port });
                was_open = false;
            }
            if tui_ws_dial(args.port, conn) {
                was_open = true;
                let _ = qput(TuiWsStatusMsg { connected: true, port: args.port });
                tui_ws_sync_queue(args.port, last_q_rev, 0);
                tui_ws_sync_playlists(args.port, last_pl_rev, 0);
            } else {
                sleep_ms(100);
                continue;
            }
        }

        let rc = rt::ws_recv_frame(conn, op, payload, 25);
        if rc == 1 {
            if op == rfc::WS_OPCODE_TEXT {
                var snap = kometa_ipc::DaemonStateSnapshot { .. };
                if kometa_ipc::snapshot_from_json(payload[..], snap) {
                    let _ = qput(TuiWsStateMsg { snap: snap });
                    if snap.queue_rev != last_q_rev {
                        tui_ws_sync_queue(args.port, last_q_rev, snap.queue_rev);
                    }
                    if snap.playlist_rev != last_pl_rev {
                        tui_ws_sync_playlists(args.port, last_pl_rev, snap.playlist_rev);
                    }
                }
            } else if op == rfc::WS_OPCODE_BINARY {
                var vis = kometa_ipc::DaemonVisPacket { .. };
                if kometa_ipc::vis_decode(payload[..], vis) {
                    let _ = qput(TuiWsVisMsg { vis: vis });
                }
            }
        } else if rc == 0 || rc == -1 {
            rt::ws_close(conn);
        }
    }
    if conn.open {
        rt::ws_close(conn);
    }
}
