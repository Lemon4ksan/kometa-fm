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
    port:      u16     = 0,
    token:     u8[128] = [0; 128],
    token_len: u8      = 0,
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

struct TuiWsPluginUiMsg {
    ui: kometa_ipc::PluginUiTreeJson = kometa_ipc::PluginUiTreeJson { .. },
}

struct TuiWsReqMsg {
    cmd:       kometa_ipc::DaemonCmd = kometa_ipc::DaemonCmd { .. },
    token:     u8[128]               = [0; 128],
    token_len: u8                    = 0,
}

struct TuiWsStopMsg {
    stop: bool = true,
}

fn tui_ws_send_req(cmd: const kometa_ipc::DaemonCmd&, token: const u8[:] = "") -> bool {
    var msg = TuiWsReqMsg { cmd: cmd, .. };
    if token.len > 0 {
        kometa_ipc::ipc_set_text8(msg.token[..], msg.token_len, token);
    }
    return qput(msg);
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
    token:        const u8[:] = "",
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
    if token.len > 0 {
        http::set_header(req, "X-Kometa-Token", token);
    }
    if content_type.len > 0 {
        http::set_header(req, "Content-Type", content_type);
    }
    if req_body.len > 0 {
        req.body.clear();
        req.body.append(req_body);
        req.rewind_buf.clear();
        req.rewindable = req.rewind_buf.try_set(req_body);
        req.body_consumed = false;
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
    token:        const u8[:] = "",
) -> bool {
    var status: i64     = 0;
    var body:   u8[>..] = [];
    return tui_http_request(port, "POST", route, content_type, req_body, status, body, token) && status == 200;
}

// Sends `cmd` synchronously via HTTP `POST /api/v1/cmd`.
fn tui_http_post_cmd(port: u16, cmd: const kometa_ipc::DaemonCmd&, token: const u8[:] = "") -> bool {
    var json_cmd: u8[>..] = [];
    guard kometa_ipc::cmd_to_json(cmd, json_cmd) else { return false; }
    return tui_http_post_ok(port, kometa_ipc::API_ROUTE_CMD, "application/json", json_cmd[..], token);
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
fn tui_http_post_apo(port: u16, apo_txt: const u8[:], token: const u8[:] = "") -> bool {
    guard apo_txt.len > 0 && apo_txt.len <= 4096 else { return false; }
    return tui_http_post_ok(port, kometa_ipc::API_ROUTE_EQ_APO, "text/plain", apo_txt, token);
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
    guard tui_parse_queue_rev_json(body[..], out_q.rev) else { return false; }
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
fn tui_http_post_playlist(port: u16, action: const u8[:], name: const u8[:], token: const u8[:] = "") -> bool {
    guard action.len > 0 && name.len > 0 && name.len <= 512 else { return false; }
    var json_body: u8[>..] = [];
    json_body.append("{\"action\":");
    json::format_string(json_body, action);
    json_body.append(",\"name\":");
    json::format_string(json_body, name);
    json_body.push('}');
    return tui_http_post_ok(port, kometa_ipc::API_ROUTE_PLAYLISTS, "application/json", json_body[..], token);
}

fn tui_client_is_safe_source_id(id: const u8[:]) -> bool {
    guard id.len > 0 && id.len <= 32 else { return false; }
    for b in id {
        let ok = (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-';
        if !ok { return false; }
    }
    return true;
}

// Reads the `X-Kometa-Token` secret from `<data_dir>/daemon.json`.
//
// Example:
//   // daemon.json: {"pid": 123, "port": 18080, "token": "abcd..."}
//   tui_read_daemon_token(dir, tok) -> true, tok = "abcd..."
fn tui_read_daemon_token(override_dir: const u8[:], out_token: u8[>..]&) -> bool {
    out_token.clear();
    var ddir: u8[>..] = [];
    guard kometa_ipc::resolve_data_dir(override_dir, ddir) && ddir.len > 0 else { return false; }
    var path: u8[>..] = [];
    kometa_ipc::ipc_path_join(ddir[..], kometa_ipc::LOCKFILE_NAME, path);
    var raw: u8[>..] = [];
    guard read_file(path[..], raw) && raw.len > 0 else { return false; }

    var r = json::reader(raw[..]);
    var scratch:   u8[>..]   = [];
    var tok_found: u8[..128] = [];
    json::each_member(r) { key =>
        if key == "token" {
            let tok = json::read_string(r, scratch);
            if tok.len > 0 && tok.len <= 128 {
                tok_found.clear();
                tok_found.append(tok);
            }
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) else {
        return false;
    }
    out_token.append(tok_found[..]);
    return out_token.len > 0;
}

// Fetches discovered source plugins via HTTP `GET /api/v1/sources`.
fn tui_http_get_sources(port: u16, out_body: u8[>..]&) -> bool {
    return tui_http_get_ok(port, kometa_ipc::API_ROUTE_SOURCES, out_body);
}

// Fetches hardware output/capture audio devices (`GET /api/v1/devices`, falling back to `/api/v1/audio/devices`).
fn tui_http_get_devices(port: u16, out_body: u8[>..]&) -> bool {
    var status: i64 = 0;
    if tui_http_request(port, "GET", "/api/v1/devices", "", "", status, out_body) && status == 200 {
        return true;
    }
    if status == 404 {
        return tui_http_get_ok(port, kometa_ipc::API_ROUTE_AUDIO_DEVS, out_body);
    }
    return false;
}

// Populates `m.data_dir` and reads `X-Kometa-Token` from `<data_dir>/daemon.json` into `m.api_token`.
fn tui_sync_daemon_token(m: TuiModel&, override_dir: const u8[:]) -> bool {
    var ddir: u8[>..] = [];
    if kometa_ipc::resolve_data_dir(override_dir, ddir) && ddir.len > 0 {
        kometa_ipc::ipc_set_text16(m.data_dir[..], m.data_dir_len, ddir[..]);
    }
    var tok: u8[>..] = [];
    guard tui_read_daemon_token(override_dir, tok) else { return false; }
    kometa_ipc::ipc_set_text8(m.api_token[..], m.api_token_len, tok[..]);
    return m.api_token_len > 0;
}

// Saves a source plugin's configuration (`POST /api/v1/sources/<id>/config`, fallback `/api/v1/sources/config`).
fn tui_http_post_source_config(
    port:      u16,
    source_id: const u8[:],
    json_body: const u8[:],
    token:     const u8[:],
) -> bool {
    guard tui_client_is_safe_source_id(source_id) && json_body.len > 0 else { return false; }
    let route = str("/api/v1/sources/", source_id, "/config");
    var status: i64     = 0;
    var resp:   u8[>..] = [];
    if tui_http_request(port, "POST", route[..], "application/json", json_body, status, resp, token) && status == 200 {
        return true;
    }
    if status == 404 {
        return tui_http_post_ok(port, kometa_ipc::API_ROUTE_SOURCES_CFG, "application/json", json_body, token);
    }
    return false;
}

// Sends a source plugin UI/control action (`POST /api/v1/sources/<id>/action`).
fn tui_http_post_source_action(
    port:      u16,
    source_id: const u8[:],
    json_body: const u8[:],
    token:     const u8[:],
) -> bool {
    guard tui_client_is_safe_source_id(source_id) && json_body.len > 0 else { return false; }
    let route = str("/api/v1/sources/", source_id, "/action");
    var status: i64     = 0;
    var resp:   u8[>..] = [];
    return tui_http_request(port, "POST", route[..], "application/json", json_body, status, resp, token) && status == 200;
}

// Stops/deactivates the active external source (`POST /api/v1/sources/stop`, fallback `SourceDeactivate`).
fn tui_http_post_source_stop(port: u16, source_id: const u8[:], token: const u8[:]) -> bool {
    var body: u8[>..] = [];
    body.append("{\"id\":");
    json::format_string(body, source_id);
    body.push('}');
    var status: i64     = 0;
    var resp:   u8[>..] = [];
    if tui_http_request(port, "POST", "/api/v1/sources/stop", "application/json", body[..], status, resp, token) && status == 200 {
        return true;
    }
    if status == 404 {
        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SourceDeactivate, .. };
        if source_id.len > 0 { kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, source_id); }
        return tui_http_post_cmd(port, cmd, token);
    }
    return false;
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
    var pid:  i64 = 0;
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

fn tui_ws_complete_upgrade(
    tr:         net::Transport,
    host:       const u8[:],
    target:     const u8[:],
    timeout_ms: u32,
    out_conn:   rt::WsConn&,
) -> bool {
    rt::ws_close(out_conn);
    var t = tr;
    var committed = false;
    defer if !committed { t.close(); };

    var nonce: u8[16] = [0; 16];
    defer core::secure_zeroize_16(nonce);
    guard core::csprng_fill(nonce[..]) else { return false; }

    var client_key: u8[..64] = [];
    rt::generate_websocket_key(nonce, client_key);
    var req_wire: u8[..2048] = [];
    defer core::secure_zeroize_slice(req_wire[..]);
    guard wcli::build_ws_client_upgrade_wire(host, target, client_key[..], "", "", req_wire) else {
        return false;
    }

    var head:      u8[..8192] = [];
    var leftover:  u8[>..]    = [];
    var neg_proto: u8[..64]   = [];
    guard rt::send_all_transport(t, req_wire[..]) &&
        rt::read_http1_head(t, head, leftover, timeout_ms) &&
        wcli::validate_ws_client_upgrade_head(head[..], client_key[..], "", neg_proto) else {
        return false;
    }
    wcli::finalize_client_ws_conn(out_conn, t, neg_proto[..], leftover[..]);
    committed = true;
    return true;
}

fn tui_ws_dial(port: u16, conn: rt::WsConn&) -> bool {
    guard port > 0 else { return false; }
    let fd = net::tcp_connect("127.0.0.1", port, 1500);
    guard fd > 0 else { return false; }
    let tr = net::Transport.Tcp { fd: fd };
    let host = str("127.0.0.1:", port);
    guard tui_ws_complete_upgrade(tr, host[..], kometa_ipc::API_ROUTE_WS, 1500, conn) else {
        return false;
    }
    let _ = rt::ws_send_text(conn, "sub:state");
    let _ = rt::ws_send_text(conn, "sub:vis");
    let _ = rt::ws_send_text(conn, "sub:plugin_ui");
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
    loop { let _, ok = qpoll<TuiWsPluginUiMsg>(); if !ok { break; } }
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

struct TuiWsRevs {
    q:  u64 = 0,
    pl: u64 = 0,
}

// Background WebSocket + command queue actor pumping `state` JSON and binary `VIS1` frames.
thread_fn tui_ws_worker(args: TuiWsArgs) {
    qlimit<TuiWsVisMsg>(4);
    let _ = net::tcp_init();
    var conn = rt::WsConn { .. };
    var was_open = false;
    var revs = TuiWsRevs { .. };
    var op:      u8      = 0;
    var payload: u8[>..] = [];

    loop {
        let _, stop_req = qpoll<TuiWsStopMsg>();

        loop {
            let req, has_req = qpoll<TuiWsReqMsg>();
            if !has_req { break; }
            let tok = if req.token_len > 0 {
                kometa_ipc::ipc_text(req.token[..], req.token_len)
            } else {
                kometa_ipc::ipc_text(args.token[..], args.token_len)
            };
            let _ = tui_http_post_cmd(args.port, req.cmd, tok);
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
                tui_ws_sync_queue(args.port, revs.q, 0);
                tui_ws_sync_playlists(args.port, revs.pl, 0);
            } else {
                sleep_ms(100);
                continue;
            }
        }

        let rc = rt::ws_recv_frame(conn, op, payload, 25);
        if rc == 1 {
            if op == rfc::WS_OPCODE_TEXT {
                if kometa_ipc::plugin_ws_msg_type(payload[..]) == kometa_ipc::PluginWsMsgKind.PluginUi {
                    var ui_msg = kometa_ipc::PluginUiTreeJson { .. };
                    var ui_tree = kometa_ipc::UiTree { .. };
                    if kometa_ipc::plugin_ui_to_msg(payload[..], ui_msg, ui_tree) {
                        let _ = qput(TuiWsPluginUiMsg { ui: ui_msg });
                    }
                } else {
                    var snap = kometa_ipc::DaemonStateSnapshot { .. };
                    if kometa_ipc::snapshot_from_json(payload[..], snap) {
                        let _ = qput(TuiWsStateMsg { snap: snap });
                        if snap.queue_rev != revs.q {
                            tui_ws_sync_queue(args.port, revs.q, snap.queue_rev);
                        }
                        if snap.playlist_rev != revs.pl {
                            tui_ws_sync_playlists(args.port, revs.pl, snap.playlist_rev);
                        }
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
