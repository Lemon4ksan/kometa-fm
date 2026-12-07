// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui client tests ok
import std;
import os;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";
import loon from "../vendor/loon";
import kometa_dsp from "..";
import kometa_ipc from "../ipc";
import kometa_tui from "../tui";

namespace core = wing_core;
namespace net = wing_net;
namespace rt = wing_realtime;
namespace rfc = wing_rfc;

struct MockServerArgs {
    port: u16 = 0,
}

struct MockServerReady {
    port: u16 = 0,
}

struct MockServerStop {
    stop: bool = true,
}

struct MockCapturedCmd {
    cmd: kometa_ipc::DaemonCmd = kometa_ipc::DaemonCmd { .. },
}

thread_fn mock_hub_worker(args: MockServerArgs) {
    guard net::tcp_init() else { return; }
    let lfd = net::tcp_listen("127.0.0.1", args.port, 16);
    guard lfd > 0 else { return; }
    defer net::tcp_close(lfd);
    let _ = net::tcp_set_nonblocking(lfd, true);
    let port = net::tcp_getsockname_port(lfd);
    let _ = qput(MockServerReady { port: port });

    var ws_conn = rt::WsConn { .. };
    var has_ws = false;
    var pushed = false;

    loop {
        let _, stop_req = qpoll<MockServerStop>();
        if stop_req { break; }

        let cfd = net::tcp_accept_nonblocking(lfd);
        if cfd > 0 {
            let tr = net::Transport.Tcp { fd: cfd };
            var head:     u8[..8192] = [];
            var leftover: u8[>..]    = [];
            if rt::read_http1_head(tr, head, leftover, 500) {
                let key_val, kcnt = rt::find_http1_header_counted(head[..], "Sec-WebSocket-Key");
                if kcnt >= 1 && key_val.len > 0 {
                    var accept_key: u8[..64] = [];
                    rt::compute_websocket_accept(key_val, accept_key);
                    let resp = str(
                        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ",
                        accept_key[..],
                        "\r\n\r\n",
                    );
                    if net::tcp_send(cfd, resp[..]) == resp.len {
                        let _ = net::tcp_set_nonblocking(cfd, true);
                        ws_conn.tr = tr;
                        ws_conn.ws = rt::new_websocket_session(false);
                        ws_conn.rx_buf.clear();
                        ws_conn.open = true;
                        has_ws = true;
                    } else { tr.close(); }
                } else {
                    var cl: i64 = 0;
                    let cl_val, cl_cnt = rt::find_http1_header_counted(head[..], "Content-Length");
                    if cl_cnt >= 1 && cl_val.len > 0 {
                        var v: i64 = 0;
                        for b in cl_val {
                            if b >= '0' && b <= '9' { v = v * 10 + (b - '0'); }
                        }
                        cl = v;
                    }
                    var body: u8[>..] = [];
                    body.append(leftover[..]);
                    var tmp: u8[1024] = [0; 1024];
                    while body.len < cl {
                        let n = net::tcp_recv_slice(cfd, tmp[..], 300);
                        if n <= 0 { break; }
                        body.append(tmp[..n]);
                    }
                    if find(head[..], "GET /api/v1/presets") >= 0 {
                        let res = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 27\r\nConnection: close\r\n\r\n{\"presets\":[\"Warm\",\"Club\"]}";
                        let _ = net::tcp_send(cfd, res);
                    } else if find(head[..], "GET /api/v1/eq/apo") >= 0 {
                        let apo = "Preamp: -1.5 dB\nFilter 1: ON PK Fc 500 Hz Gain 3.0 dB Q 1.2\n";
                        let res = str("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: ", apo.len, "\r\nConnection: close\r\n\r\n", apo);
                        let _ = net::tcp_send(cfd, res[..]);
                    } else if find(head[..], "POST /api/v1/eq/apo") >= 0 {
                        let res = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}";
                        let _ = net::tcp_send(cfd, res);
                    } else {
                        var cmd = kometa_ipc::DaemonCmd { .. };
                        if cl > 0 && kometa_ipc::cmd_from_json(body[..cl], cmd) {
                            let _ = qput(MockCapturedCmd { cmd: cmd });
                        }
                        let res = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}";
                        let _ = net::tcp_send(cfd, res);
                    }
                    tr.close();
                }
            } else {
                tr.close();
            }
        }

        if has_ws && !pushed {
            // Drain sub messages briefly then broadcast state + VIS1
            var op:  u8      = 0;
            var pay: u8[>..] = [];
            for _ in 4 {
                let _ = rt::ws_recv_frame(ws_conn, op, pay, 5);
            }
            var snap = kometa_ipc::DaemonStateSnapshot {
                state_ver: 9,
                playing:   true,
                volume:    0.75,
                eq_mode:   0,
                ..
            };
            kometa_ipc::ipc_set_text8(snap.title, snap.title_len, "Night FM");
            var sj: u8[>..] = [];
            let _ = kometa_ipc::snapshot_to_json(snap, sj);
            let _ = rt::ws_send_text(ws_conn, sj[..]);

            var vp = kometa_ipc::DaemonVisPacket { seq: 42, playing: true, l_peak_db: -3.5, .. };
            var vbin: u8[>..] = [];
            let _ = kometa_ipc::vis_encode(vp, vbin);
            let _ = rt::ws_send_binary(ws_conn, vbin[..]);
            pushed = true;
        }
        sleep_ms(5);
    }
    if has_ws { ws_conn.tr.close(); }
}

fn test_local_model_and_eq_curve() {
    var m = kometa_tui::TuiModel { .. };
    kometa_tui::model_init(m);
    assert(m.log_freqs[0] > 19.0 && m.log_freqs[0] < 21.0);
    assert(m.log_freqs[127] > 19900.0 && m.log_freqs[127] < 20100.0);

    var snap = kometa_ipc::DaemonStateSnapshot {
        state_ver:     3,
        eq_mode:       0,
        eq_band_count: 1,
        ..
    };
    snap.eq_bands[0] = kometa_ipc::EqBandDto {
        enabled: true, channel: 0, kind: 5, freq_hz: 1000.0, q: 1.4, gain_db: 9.0,
    };
    kometa_tui::model_sync_snapshot(m, snap);
    assert(m.local_eq.band_count == 1);
    assert(m.peak_gain_db > 8.5);
    assert(m.mag_db[68] > m.mag_db[0]);
}

fn test_client_ws_and_http() {
    let tid_srv = thread_spawn(mock_hub_worker, MockServerArgs { port: 0 });
    let ready = qget<MockServerReady>();
    assert(ready.port > 0);

    var plist = kometa_ipc::DaemonPresetList { .. };
    assert(kometa_tui::tui_http_get_presets(ready.port, plist));
    assert(plist.count == 2);
    assert(kometa_ipc::ipc_text(plist.names[0][..], plist.lens[0]) == "Warm");

    let cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: 0.68, .. };
    assert(kometa_tui::tui_http_post_cmd(ready.port, cmd));
    let cap = qget<MockCapturedCmd>();
    assert(cap.cmd.kind == kometa_ipc::DaemonCmdKind.SetVolume && cap.cmd.arg_f64 > 0.67);

    var apo_out: u8[>..] = [];
    assert(kometa_tui::tui_http_get_apo(ready.port, apo_out));
    assert(find(apo_out[..], "Preamp: -1.5 dB") >= 0);
    assert(kometa_tui::tui_http_post_apo(ready.port, apo_out[..]));
    assert(!kometa_tui::tui_http_post_apo(ready.port, ""));

    let tid_ws = thread_spawn(kometa_tui::tui_ws_worker, kometa_tui::TuiWsArgs { port: ready.port });
    var got_s = false;
    var got_v = false;
    for _ in 100 {
        let sm, ok_s = qpoll<kometa_tui::TuiWsStateMsg>();
        if ok_s && sm.snap.state_ver == 9 && kometa_ipc::ipc_text(sm.snap.title, sm.snap.title_len) == "Night FM" {
            got_s = true;
        }
        let vm, ok_v = qpoll<kometa_tui::TuiWsVisMsg>();
        if ok_v && vm.vis.seq == 42 && vm.vis.playing {
            got_v = true;
        }
        if got_s && got_v { break; }
        sleep_ms(10);
    }
    assert(got_s && got_v);

    assert(qput(kometa_tui::TuiWsStopMsg { stop: true }));
    assert(thread_wait(tid_ws));
    kometa_tui::tui_ws_drain_queues();
    assert(qput(MockServerStop { stop: true }));
    assert(thread_wait(tid_srv));
}

fn main() {
    test_local_model_and_eq_curve();
    test_client_ws_and_http();
    print("tui client tests ok\n");
}
