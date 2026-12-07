// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Isolated HTTP/1.1 + WebSocket client actor (`thread_fn tui_ws_worker`) and daemon discovery/spawn.
namespace kometa_tui;

import std;
import os;
import kometa_ipc from "../ipc";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace core = wing_core;
namespace net = wing_net;
namespace rt = wing_realtime;
namespace rfc = wing_rfc;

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

fn tui_parse_status(head: const u8[:]) -> i64, bool {
    guard head.len >= 12 && starts_with(head, "HTTP/1.") else { return 0, false; }
    let sp = find(head, " ");
    guard sp > 0 && sp + 4 <= head.len else { return 0, false; }
    let d0 = head[sp + 1];
    let d1 = head[sp + 2];
    let d2 = head[sp + 3];
    guard d0 >= '0' && d0 <= '9' && d1 >= '0' && d1 <= '9' && d2 >= '0' && d2 <= '9' else {
        return 0, false;
    }
    let c0: i64 = d0 - '0';
    let c1: i64 = d1 - '0';
    let c2: i64 = d2 - '0';
    return c0 * 100 + c1 * 10 + c2, true;
}

fn tui_http_exchange(port: u16, req_wire: const u8[:], out_status: i64&, out_body: u8[>..]&) -> bool {
    out_status = 0;
    out_body.clear();
    guard port > 0 else { return false; }
    let fd = net::tcp_connect("127.0.0.1", port, 1500);
    guard fd > 0 else { return false; }
    defer net::tcp_close(fd);
    guard net::tcp_send(fd, req_wire) == req_wire.len else { return false; }

    var raw:   u8[>..]  = [];
    var chunk: u8[4096] = [0; 4096];
    for _ in 64 {
        let n = net::tcp_recv_slice(fd, chunk[..], 1500);
        if n <= 0 { break; }
        raw.append(chunk[..n]);
        if raw.len >= 262144 { break; }
    }
    let hdr_end = core::fast_find_crlfcrlf(raw[..]);
    guard hdr_end > 0 else { return false; }
    let code, ok_c = tui_parse_status(raw[..hdr_end]);
    guard ok_c else { return false; }
    out_status = code;
    if hdr_end + 4 < raw.len {
        out_body.append(raw[(hdr_end + 4)..]);
    }
    return true;
}

// Sends `cmd` synchronously via HTTP `POST /api/v1/cmd`.
fn tui_http_post_cmd(port: u16, cmd: const kometa_ipc::DaemonCmd&) -> bool {
    var json_cmd: u8[>..] = [];
    guard kometa_ipc::cmd_to_json(cmd, json_cmd) else { return false; }
    let wire = str(
        "POST ",
        kometa_ipc::API_ROUTE_CMD,
        " HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: ",
        json_cmd.len,
        "\r\nConnection: close\r\n\r\n",
        json_cmd[..],
    );
    var status: i64     = 0;
    var body:   u8[>..] = [];
    return tui_http_exchange(port, wire[..], status, body) && status == 200;
}

// Fetches saved EQ preset names via HTTP `GET /api/v1/presets`.
fn tui_http_get_presets(port: u16, out_list: kometa_ipc::DaemonPresetList&) -> bool {
    let wire = str("GET ", kometa_ipc::API_ROUTE_PRESETS, " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    var status: i64     = 0;
    var body:   u8[>..] = [];
    guard tui_http_exchange(port, wire[..], status, body) && status == 200 else { return false; }
    return kometa_ipc::presets_from_json(body[..], out_list);
}

// Downloads current Equalizer APO config text via HTTP `GET /api/v1/eq/apo`.
fn tui_http_get_apo(port: u16, out_apo: u8[>..]&) -> bool {
    out_apo.clear();
    let wire = str("GET ", kometa_ipc::API_ROUTE_EQ_APO, " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    var status: i64 = 0;
    return tui_http_exchange(port, wire[..], status, out_apo) && status == 200;
}

// Uploads raw Equalizer APO `.txt` rules via `POST /api/v1/eq/apo`.
fn tui_http_post_apo(port: u16, apo_txt: const u8[:]) -> bool {
    guard apo_txt.len > 0 && apo_txt.len <= 4096 else { return false; }
    let wire = str(
        "POST ",
        kometa_ipc::API_ROUTE_EQ_APO,
        " HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nContent-Length: ",
        apo_txt.len,
        "\r\nConnection: close\r\n\r\n",
        apo_txt,
    );
    var status: i64     = 0;
    var body:   u8[>..] = [];
    return tui_http_exchange(port, wire[..], status, body) && status == 200;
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
    let fd = net::tcp_connect("127.0.0.1", port, 1500);
    guard fd > 0 else { return false; }
    let req = str(
        "GET ",
        kometa_ipc::API_ROUTE_WS,
        " HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
    );
    guard net::tcp_send(fd, req[..]) == req.len else {
        net::tcp_close(fd);
        return false;
    }
    let tr = net::Transport.Tcp { fd: fd };
    var head:     u8[..8192] = [];
    var leftover: u8[>..]    = [];
    guard rt::read_http1_head(tr, head, leftover, 1500) else {
        tr.close();
        return false;
    }
    let code, ok_c = rt::parse_http1_status_code(head[..]);
    guard ok_c && code == 101 else {
        tr.close();
        return false;
    }
    conn.tr = tr;
    conn.ws = rt::new_websocket_session(true);
    conn.rx_buf.clear();
    if leftover.len > 0 { conn.rx_buf.append(leftover[..]); }
    conn.open = true;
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
}

// Background WebSocket + command queue actor pumping `state` JSON and binary `VIS1` frames.
thread_fn tui_ws_worker(args: TuiWsArgs) {
    qlimit<TuiWsVisMsg>(4);
    let _ = net::tcp_init();
    var conn = rt::WsConn { .. };
    var was_open = false;
    var op:      u8      = 0;
    var payload: u8[>..] = [];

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
