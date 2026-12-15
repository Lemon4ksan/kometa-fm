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
import loon from "nicodes/loon@v0.7.1";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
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
    var push_stage: i32 = 0;
    var ws_q_reqs:  i64 = 0;
    var ws_pl_reqs: i64 = 0;
    var cur_q_rev:  u64 = 2;
    var cur_pl_rev: u64 = 7;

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
                        ws_q_reqs = 0;
                        ws_pl_reqs = 0;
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
                    } else if find(head[..], "GET /api/v1/large52k") >= 0 {
                        var big: u8[>..] = [];
                        for bi in 53248 {
                            big.push(('A' + (bi % 26)) as! u8);
                        }
                        let hdr = str("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: ", big.len, "\r\nConnection: close\r\n\r\n");
                        let _ = net::tcp_send(cfd, hdr[..]);
                        var off: i64 = 0;
                        while off < big.len {
                            let step = min(1024, big.len - off);
                            let _ = net::tcp_send(cfd, big[off..(off + step)]);
                            off += step;
                        }
                    } else if find(head[..], "GET /api/v1/queue") >= 0 {
                        var refs:     kometa_ipc::QueueItemRef[128] = [kometa_ipc::QueueItemRef { .. }; 128];
                        var uri_pool: u8[>..]                       = [];
                        var lbl_pool: u8[>..]                       = [];
                        var u_spans:  i64[256]                      = [0; 256];
                        var l_spans:  i64[256]                      = [0; 256];
                        for qi in 128 {
                            u_spans[qi * 2] = uri_pool.len;
                            uri_pool.append(str("file:///music/album_long_folder_name_0123456789/track_", qi, "_audio_file_name_padding_abcdef.flac")[..]);
                            u_spans[qi * 2 + 1] = uri_pool.len;
                            l_spans[qi * 2] = lbl_pool.len;
                            lbl_pool.append(str("Track ", qi, " (rev ", cur_q_rev, ") — Test Long Title Padding 0123456789")[..]);
                            l_spans[qi * 2 + 1] = lbl_pool.len;
                        }
                        for qi in 128 {
                            refs[qi] = kometa_ipc::QueueItemRef {
                                uri:         uri_pool[u_spans[qi * 2]..u_spans[qi * 2 + 1]],
                                label:       lbl_pool[l_spans[qi * 2]..l_spans[qi * 2 + 1]],
                                duration_ms: 180000 + (qi as u64) * 1000,
                                is_stream:   false,
                            };
                        }
                        var qtxt = kometa_ipc::DaemonQueueText { .. };
                        let _ = kometa_ipc::ipc_encode_queue_text(cur_q_rev, 0, 128, refs[..], qtxt);
                        let qraw = kometa_ipc::ipc_text(qtxt.data, qtxt.len);
                        let hdr = str("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ", qraw.len, "\r\nConnection: close\r\n\r\n");
                        let _ = net::tcp_send(cfd, hdr[..]);
                        var off: i64 = 0;
                        while off < qraw.len {
                            let step = min(1024, qraw.len - off);
                            let _ = net::tcp_send(cfd, qraw[off..(off + step)]);
                            off += step;
                        }
                        if has_ws { ws_q_reqs += 1; }
                    } else if find(head[..], "GET /api/v1/playlists") >= 0 {
                        var plist = kometa_ipc::DaemonPlaylistList { rev: cur_pl_rev, count: 2, .. };
                        kometa_ipc::ipc_set_text8(plist.active, plist.active_len, "NightMix");
                        kometa_ipc::ipc_set_text8(plist.names[0][..], plist.lens[0], "NightMix");
                        kometa_ipc::ipc_set_text8(plist.names[1][..], plist.lens[1], "Chill\\Set");
                        var pjson: u8[>..] = [];
                        kometa_ipc::playlists_to_json(plist, pjson);
                        let res = str("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ", pjson.len, "\r\nConnection: close\r\n\r\n", pjson[..]);
                        let _ = net::tcp_send(cfd, res[..]);
                        if has_ws { ws_pl_reqs += 1; }
                    } else if find(head[..], "POST /api/v1/playlists") >= 0 {
                        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistSave, .. };
                        if cl > 0 {
                            kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, body[..cl]);
                            let _ = qput(MockCapturedCmd { cmd: cmd });
                        }
                        let res = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}";
                        let _ = net::tcp_send(cfd, res);
                    } else if find(head[..], "GET /api/v1/eq/apo") >= 0 {
                        let apo = "Preamp: -1.5 dB\nFilter 1: ON PK Fc 500 Hz Gain 3.0 dB Q 1.2\n";
                        let res = str("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: ", apo.len, "\r\nConnection: close\r\n\r\n", apo);
                        let _ = net::tcp_send(cfd, res[..]);
                    } else if find(head[..], "GET /api/v1/sources") >= 0 {
                        let sjson = "{\"rev\":1,\"active\":\"soloist\",\"sources\":[{\"id\":\"soloist\",\"name\":\"Soloist\",\"status\":\"ready\",\"active\":true,\"settings_schema\":[{\"key\":\"api_key\",\"label\":\"API Key\",\"type\":\"secret\",\"required\":true}],\"saved_settings_masked\":{\"api_key\":\"********\"}}]}";
                        let res = str("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ", sjson.len, "\r\nConnection: close\r\n\r\n", sjson);
                        let _ = net::tcp_send(cfd, res[..]);
                    } else if find(head[..], "GET /api/v1/devices") >= 0 {
                        let djson = "{\"rev\":1,\"backend\":\"WASAPI\",\"active_output_id\":\"out-1\",\"output_devices\":[{\"id\":\"out-1\",\"name\":\"Studio DAC\",\"is_default\":true}],\"capture_devices\":[{\"id\":\"cap-1\",\"name\":\"Mic\",\"is_default\":true}]}";
                        let res = str("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ", djson.len, "\r\nConnection: close\r\n\r\n", djson);
                        let _ = net::tcp_send(cfd, res[..]);
                    } else if find(head[..], "POST /api/v1/sources/") >= 0 {
                        let tok_v, tok_cnt = rt::find_http1_header_counted(head[..], "X-Kometa-Token");
                        if tok_cnt >= 1 && tok_v == "tok-secret-42" {
                            let res = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}";
                            let _ = net::tcp_send(cfd, res);
                        } else {
                            let res = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 12\r\nConnection: close\r\n\r\n{\"ok\":false}";
                            let _ = net::tcp_send(cfd, res);
                        }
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

        if has_ws && push_stage == 0 {
            // Drain sub messages briefly then broadcast state + VIS1
            var op:  u8      = 0;
            var pay: u8[>..] = [];
            for _ in 4 {
                let _ = rt::ws_recv_frame(ws_conn, op, pay, 5);
            }
            var snap = kometa_ipc::DaemonStateSnapshot {
                state_ver:    9,
                playing:      true,
                volume:       0.75,
                eq_mode:      0,
                queue_rev:    cur_q_rev,
                playlist_rev: cur_pl_rev,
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
            push_stage = 1;
        } else if has_ws && push_stage == 1 && ws_q_reqs >= 1 && ws_pl_reqs >= 1 {
            cur_q_rev = 3;
            cur_pl_rev = 8;
            var snap2 = kometa_ipc::DaemonStateSnapshot {
                state_ver:    10,
                playing:      true,
                volume:       0.75,
                eq_mode:      0,
                queue_rev:    cur_q_rev,
                playlist_rev: cur_pl_rev,
                ..
            };
            kometa_ipc::ipc_set_text8(snap2.title, snap2.title_len, "Night FM");
            var sj2: u8[>..] = [];
            let _ = kometa_ipc::snapshot_to_json(snap2, sj2);
            let _ = rt::ws_send_text(ws_conn, sj2[..]);
            let pui = "{\"type\":\"plugin_ui\",\"id\":\"soloist\",\"revision\":3,\"root\":{\"kind\":\"text\",\"label\":\"Paired\"}}";
            let _ = rt::ws_send_text(ws_conn, pui);
            push_stage = 2;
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

    // Marquee reset generation tracks title changes and stays steady across position ticks
    m.ui_tick = 100;
    snap.position_ms = 5000;
    kometa_tui::model_sync_snapshot(m, snap);
    assert(m.title_marquee_gen == 0);
    kometa_ipc::ipc_set_text8(snap.title, snap.title_len, "New Track Title");
    kometa_tui::model_sync_snapshot(m, snap);
    assert(m.title_marquee_gen == 100);

    // Layout Screen-3 prefs sync cleanly
    m.q_split_pct = 62;
    m.q_right_split_pct = 38;
    kometa_ipc::ipc_set_text16(m.browser_dir, m.browser_dir_len, "C:\\Music");
    kometa_tui::model_save_prefs_to_layout(m);
    assert(m.vis_layout.dirty_save);
    m.q_split_pct = 54;
    m.browser_dir_len = 0;
    kometa_tui::model_sync_prefs_from_layout(m);
    assert(m.q_split_pct == 62 && m.q_right_split_pct == 38);
    assert(kometa_ipc::ipc_text(m.browser_dir, m.browser_dir_len) == "C:\\Music");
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

    // Large 52 KiB (53248 B) chunked HTTP response succeeds cleanly without 4K/16K truncation
    var big_st:   i64     = 0;
    var big_body: u8[>..] = [];
    assert(kometa_tui::tui_http_request(ready.port, "GET", "/api/v1/large52k", "", "", big_st, big_body));
    assert(big_st == 200 && big_body.len == 53248);
    assert(big_body[0] == 'A' && big_body[53247] == ('A' + (53247 % 26)));

    // Full queue HTTP GET (~49 KiB cap) + TuiFullQueueCache decode
    var q_pkt = kometa_ipc::DaemonQueueText { .. };
    assert(kometa_tui::tui_http_get_queue(ready.port, q_pkt));
    assert(q_pkt.rev == 2 && q_pkt.len > 16384);
    var q_cache = kometa_tui::TuiFullQueueCache { .. };
    assert(kometa_tui::model_sync_queue_text(q_cache, q_pkt));
    assert(q_cache.rev == 2 && q_cache.count == 128 && q_cache.total == 128);
    assert(kometa_ipc::ipc_text(q_cache.items[0].uri, q_cache.items[0].uri_len) != "");
    assert(find(kometa_ipc::ipc_text(q_cache.items[127].title, q_cache.items[127].title_len), "Track 127") >= 0);

    // Playlists HTTP GET + POST CRUD with JSON escaping
    var pl_list = kometa_ipc::DaemonPlaylistList { .. };
    assert(kometa_tui::tui_http_get_playlists(ready.port, pl_list));
    assert(pl_list.rev == 7 && pl_list.count == 2);
    assert(kometa_ipc::ipc_text(pl_list.active, pl_list.active_len) == "NightMix");
    assert(kometa_ipc::ipc_text(pl_list.names[1][..], pl_list.lens[1]) == "Chill\\Set");

    assert(kometa_tui::tui_http_post_playlist(ready.port, "save", "My \"Mix\" \\ 1"));
    let pl_cap = qget<MockCapturedCmd>();
    assert(pl_cap.cmd.kind == kometa_ipc::DaemonCmdKind.PlaylistSave);
    assert(find(kometa_ipc::ipc_text(pl_cap.cmd.text, pl_cap.cmd.text_len), "My \\\"Mix\\\" \\\\ 1") >= 0);
    assert(!kometa_tui::tui_http_post_playlist(ready.port, "save", ""));

    // Sources / Devices HTTP endpoints + X-Kometa-Token header gating
    var src_raw: u8[>..] = [];
    assert(kometa_tui::tui_http_get_sources(ready.port, src_raw));
    var scat = kometa_tui::TuiSourcesCatalog { .. };
    assert(kometa_tui::tui_sources_decode_json(src_raw[..], scat) && scat.count == 1 && scat.setting_count == 1);
    assert(scat.settings[0].has_saved && scat.settings[0].value_len == 0);
    var dev_raw: u8[>..] = [];
    assert(kometa_tui::tui_http_get_devices(ready.port, dev_raw));
    var dcat = kometa_tui::TuiAudioDevicesCatalog { .. };
    assert(kometa_tui::tui_devices_decode_json(dev_raw[..], dcat) && dcat.out_count == 1 && dcat.cap_count == 1);
    assert(!kometa_tui::tui_http_post_source_config(ready.port, "soloist", "{\"settings\":{}}", "wrong-tok"));
    assert(kometa_tui::tui_http_post_source_config(ready.port, "soloist", "{\"settings\":{}}", "tok-secret-42"));
    assert(kometa_tui::tui_http_post_source_action(ready.port, "soloist", "{\"action\":\"pair\"}", "tok-secret-42"));
    assert(kometa_tui::tui_http_post_source_stop(ready.port, "soloist", "tok-secret-42"));

    let tid_ws = thread_spawn(kometa_tui::tui_ws_worker, kometa_tui::TuiWsArgs { port: ready.port });
    var got_s = false;
    var got_v = false;
    var got_q_init = false;
    var got_q_rev3 = false;
    var got_pl_init = false;
    var got_pl_rev8 = false;
    var got_pui = false;
    for _ in 200 {
        let sm, ok_s = qpoll<kometa_tui::TuiWsStateMsg>();
        if ok_s && sm.snap.state_ver == 9 && kometa_ipc::ipc_text(sm.snap.title, sm.snap.title_len) == "Night FM" {
            got_s = true;
        }
        let vm, ok_v = qpoll<kometa_tui::TuiWsVisMsg>();
        if ok_v && vm.vis.seq == 42 && vm.vis.playing {
            got_v = true;
        }
        let qm, ok_q = qpoll<kometa_tui::TuiWsQueueMsg>();
        if ok_q {
            if qm.queue.rev == 2 && kometa_tui::model_sync_queue_text(q_cache, qm.queue) && q_cache.count == 128 {
                got_q_init = true;
            } else if qm.queue.rev == 3 && kometa_tui::model_sync_queue_text(q_cache, qm.queue) && q_cache.count == 128 {
                got_q_rev3 = true;
            }
        }
        let pm, ok_p = qpoll<kometa_tui::TuiWsPlaylistsMsg>();
        if ok_p {
            if pm.playlists.rev == 7 && pm.playlists.count == 2 {
                got_pl_init = true;
            } else if pm.playlists.rev == 8 && pm.playlists.count == 2 {
                got_pl_rev8 = true;
            }
        }
        let um, ok_u = qpoll<kometa_tui::TuiWsPluginUiMsg>();
        if ok_u && um.ui.revision == 3 && kometa_ipc::ipc_text(um.ui.id[..], um.ui.id_len) == "soloist" {
            got_pui = true;
        }
        if got_s && got_v && got_q_init && got_q_rev3 && got_pl_init && got_pl_rev8 && got_pui { break; }
        sleep_ms(10);
    }
    assert(got_s && got_v && got_q_init && got_q_rev3 && got_pl_init && got_pl_rev8 && got_pui);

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
