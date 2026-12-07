// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: daemon hub sync tests ok
import std;
import os;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import kometa from "..";
import kometa_audio from "../audio";
import kometa_ipc from "../ipc";
import kometa_daemon from "../daemon";

namespace core = wing_core;
namespace net = wing_net;
namespace rt = wing_realtime;
namespace rfc = wing_rfc;

fn http_exchange_localhost(
    port:     u16,
    req_wire: const u8[:],
    out_resp: u8[>..]&,
) -> bool {
    out_resp.clear();
    let fd = net::tcp_connect("127.0.0.1", port, 2000);
    guard fd > 0 else { return false; }
    defer net::tcp_close(fd);
    guard net::tcp_send(fd, req_wire) == req_wire.len else { return false; }

    var chunk: u8[4096] = [0; 4096];
    for _ in 64 {
        let n = net::tcp_recv_slice(fd, chunk[..], 500);
        if n <= 0 { break; }
        out_resp.append(chunk[..n]);
    }
    return out_resp.len > 0;
}

fn ws_connect_localhost(port: u16, conn: rt::WsConn&) -> bool {
    let fd = net::tcp_connect("127.0.0.1", port, 2000);
    guard fd > 0 else { return false; }
    let req = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";
    guard net::tcp_send(fd, req) == req.len else {
        net::tcp_close(fd);
        return false;
    }
    let tr = net::Transport.Tcp { fd: fd };
    var head:     u8[..8192] = [];
    var leftover: u8[>..]    = [];
    guard rt::read_http1_head(tr, head, leftover, 2000) else {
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
    return true;
}

fn daemon_pump_steps(
    eng:       kometa_daemon::PlayerEngine&,
    meta:      kometa_ipc::HubMetaMsg&,
    steps:     i64,
    last_sent: u64&,
) {
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    var vis = kometa_ipc::DaemonVisPacket { .. };
    for _ in steps {
        let _ = kometa_daemon::daemon_step_once(eng, meta, 16, last_sent, snap, vis);
        sleep_ms(5);
    }
}

fn test_hub_multi_client_sync_and_vis() {
    let dir = str(".lit/cache/daemon_hub_test_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir));

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir, kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    var init_snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(init_snap);
    assert(qput(init_snap));

    let args = kometa_daemon::HubArgs { port: 0, .. };
    let tid = thread_spawn(kometa_daemon::hub_worker, args);
    var meta = qget<kometa_ipc::HubMetaMsg>();
    assert(meta.port > 0);
    let port = meta.port;

    // 1. HTTP GET /api/v1/state
    var http_resp: u8[>..] = [];
    assert(http_exchange_localhost(port, "GET /api/v1/state HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", http_resp));
    let hdr_end = core::fast_find_crlfcrlf(http_resp[..]);
    assert(hdr_end > 0);
    var http_snap = kometa_ipc::DaemonStateSnapshot { .. };
    assert(kometa_ipc::snapshot_from_json(http_resp[(hdr_end + 4)..], http_snap));
    assert(http_snap.state_ver == init_snap.state_ver);

    // 2. Connect 2 WebSocket clients and verify both receive state broadcast
    var ws1 = rt::WsConn { .. };
    var ws2 = rt::WsConn { .. };
    assert(ws_connect_localhost(port, ws1));
    assert(ws_connect_localhost(port, ws2));

    var op:      u8      = 0;
    var payload: u8[>..] = [];
    // Drain initial state messages on both
    assert(rt::ws_recv_frame(ws1, op, payload, 2000) == 1);
    assert(op == rfc::WS_OPCODE_TEXT);
    assert(rt::ws_recv_frame(ws2, op, payload, 2000) == 1);
    assert(op == rfc::WS_OPCODE_TEXT);

    // Dispatch HTTP command SetVolume=0.65 and GeneratorStart
    var cmd_body: u8[>..] = [];
    let c_vol = kometa_ipc::DaemonCmd {
        kind:    kometa_ipc::DaemonCmdKind.SetVolume,
        arg_f64: 0.65,
        ..
    };
    assert(kometa_ipc::cmd_to_json(c_vol, cmd_body));
    let post_vol = str(
        "POST /api/v1/cmd HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: ",
        cmd_body.len,
        "\r\nConnection: close\r\n\r\n",
        cmd_body[..],
    );
    assert(http_exchange_localhost(port, post_vol[..], http_resp));

    var cmd_gen: u8[>..] = [];
    let c_gen = kometa_ipc::DaemonCmd {
        kind:      kometa_ipc::DaemonCmdKind.GeneratorStart,
        arg_u8:    0,
        arg_f64:   1000.0,
        arg_f64_b: -6.0,
        ..
    };
    assert(kometa_ipc::cmd_to_json(c_gen, cmd_gen));
    let post_gen = str(
        "POST /api/v1/cmd HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: ",
        cmd_gen.len,
        "\r\nConnection: close\r\n\r\n",
        cmd_gen[..],
    );
    assert(http_exchange_localhost(port, post_gen[..], http_resp));

    var last_sent: u64 = 0;
    daemon_pump_steps(eng, meta, 20, last_sent);

    var s1 = kometa_ipc::DaemonStateSnapshot { .. };
    var s2 = kometa_ipc::DaemonStateSnapshot { .. };
    for _ in 4 {
        if rt::ws_recv_frame(ws1, op, payload, 1000) == 1 && op == rfc::WS_OPCODE_TEXT {
            let _ = kometa_ipc::snapshot_from_json(payload[..], s1);
            if s1.gen_active && s1.volume < 0.66 { break; }
        }
    }
    for _ in 4 {
        if rt::ws_recv_frame(ws2, op, payload, 1000) == 1 && op == rfc::WS_OPCODE_TEXT {
            let _ = kometa_ipc::snapshot_from_json(payload[..], s2);
            if s2.gen_active && s2.volume < 0.66 { break; }
        }
    }
    assert(s1.gen_active && s1.volume > 0.64 && s1.volume < 0.66);
    assert(s2.gen_active && s2.volume > 0.64 && s2.volume < 0.66);

    // 3. Subscribe ws1 to "vis", verify binary VIS1 delivery, then abruptly drop ws1
    assert(rt::ws_send_text(ws1, "sub:vis"));
    daemon_pump_steps(eng, meta, 25, last_sent);

    var got_vis = false;
    var vis_pkt = kometa_ipc::DaemonVisPacket { .. };
    for _ in 12 {
        if rt::ws_recv_frame(ws1, op, payload, 500) != 1 { break; }
        if op == rfc::WS_OPCODE_BINARY && kometa_ipc::vis_decode(payload[..], vis_pkt) {
            got_vis = true;
            break;
        }
    }
    assert(got_vis && vis_pkt.playing);

    // Abruptly close ws1 TCP socket without Close handshake
    ws1.tr.close();
    ws1.open = false;

    // ws2 must still receive state update after ws1 disappears
    var cmd_v2: u8[>..] = [];
    let c_v2 = kometa_ipc::DaemonCmd {
        kind:    kometa_ipc::DaemonCmdKind.SetVolume,
        arg_f64: 0.42,
        ..
    };
    assert(kometa_ipc::cmd_to_json(c_v2, cmd_v2));
    let post_v2 = str(
        "POST /api/v1/cmd HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: ",
        cmd_v2.len,
        "\r\nConnection: close\r\n\r\n",
        cmd_v2[..],
    );
    assert(http_exchange_localhost(port, post_v2[..], http_resp));
    daemon_pump_steps(eng, meta, 20, last_sent);

    var got_v2 = false;
    for _ in 6 {
        if rt::ws_recv_frame(ws2, op, payload, 1000) == 1 && op == rfc::WS_OPCODE_TEXT {
            if kometa_ipc::snapshot_from_json(payload[..], s2) && s2.volume > 0.41 && s2.volume < 0.43 {
                got_v2 = true;
                break;
            }
        }
    }
    assert(got_v2);
    rt::ws_close(ws2);

    // 4. POST /api/v1/presets rejects unknown action and deletes saved preset cleanly
    let bad_preset_req = "POST /api/v1/presets HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 30\r\nConnection: close\r\n\r\n{\"action\":\"bad\",\"name\":\"Warm\"}";
    assert(http_exchange_localhost(port, bad_preset_req, http_resp));
    assert(find(http_resp[..], "HTTP/1.1 400") >= 0);

    let save_p_req = "POST /api/v1/presets HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 35\r\nConnection: close\r\n\r\n{\"action\":\"save\",\"name\":\"HubSaved\"}";
    assert(http_exchange_localhost(port, save_p_req, http_resp));
    assert(find(http_resp[..], "HTTP/1.1 200") >= 0);
    daemon_pump_steps(eng, meta, 5, last_sent);

    let del_p_req = "POST /api/v1/presets HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 37\r\nConnection: close\r\n\r\n{\"action\":\"delete\",\"name\":\"HubSaved\"}";
    assert(http_exchange_localhost(port, del_p_req, http_resp));
    assert(find(http_resp[..], "HTTP/1.1 200") >= 0);
    daemon_pump_steps(eng, meta, 5, last_sent);
    var plist = kometa_ipc::DaemonPresetList { .. };
    assert(kometa_daemon::storage_list_presets(dir, plist) && plist.count == 0);

    assert(qput(kometa_ipc::HubStopMsg { stop: true }));
    assert(thread_wait(tid));
}

fn test_step3_wire_roundtrip() {
    var js: u8[>..] = [];
    var c1 = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, arg_i64: 1, .. };
    assert(kometa_ipc::cmd_to_json(c1, js));
    var c2 = kometa_ipc::DaemonCmd { .. };
    assert(kometa_ipc::cmd_from_json(js[..], c2));
    assert(c2.kind == kometa_ipc::DaemonCmdKind.RecordToggle && c2.arg_i64 == 1);

    var c3 = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SaveClip, arg_i64: 20, .. };
    assert(kometa_ipc::cmd_to_json(c3, js) && kometa_ipc::cmd_from_json(js[..], c2));
    assert(c2.kind == kometa_ipc::DaemonCmdKind.SaveClip && c2.arg_i64 == 20);

    var c4 = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckCueUri, .. };
    kometa_ipc::ipc_set_text16(c4.text, c4.text_len, "track_b.flac");
    assert(kometa_ipc::cmd_to_json(c4, js) && kometa_ipc::cmd_from_json(js[..], c2));
    assert(c2.kind == kometa_ipc::DaemonCmdKind.DeckCueUri && kometa_ipc::ipc_text(c2.text, c2.text_len) == "track_b.flac");

    var c5 = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckSwap, .. };
    assert(kometa_ipc::cmd_to_json(c5, js) && kometa_ipc::cmd_from_json(js[..], c2));
    assert(c2.kind == kometa_ipc::DaemonCmdKind.DeckSwap);

    var snap = kometa_ipc::DaemonStateSnapshot {
        recording:   true,
        rec_ms:      1234,
        dvr_secs:    18,
        clip_count:  3,
        cued_active: true,
        ..
    };
    kometa_ipc::ipc_set_text8(snap.cued_title, snap.cued_title_len, "track_b.flac");
    assert(kometa_ipc::snapshot_to_json(snap, js));
    var snap2 = kometa_ipc::DaemonStateSnapshot { .. };
    assert(kometa_ipc::snapshot_from_json(js[..], snap2));
    assert(snap2.recording && snap2.rec_ms == 1234 && snap2.dvr_secs == 18 && snap2.clip_count == 3);
    assert(snap2.cued_active && kometa_ipc::ipc_text(snap2.cued_title, snap2.cued_title_len) == "track_b.flac");
}

fn main() {
    test_hub_multi_client_sync_and_vis();
    test_step3_wire_roundtrip();
    print("daemon hub sync tests ok\n");
}
