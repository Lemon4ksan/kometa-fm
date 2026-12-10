// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: daemon source policy tests ok
import std;
import os;
import json;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import etch from "../../goose-etch";
import smtc from "../../goose-smtc";
import kometa from "..";
import kometa_audio from "../audio";
import kometa_ipc from "../ipc";
import kometa_daemon from "../daemon";
import kometa_ctl from "../ctl";

namespace core = wing_core;
namespace net = wing_net;
namespace rt = wing_realtime;
namespace rfc = wing_rfc;

fn http_exchange(port: u16, req_wire: const u8[:], out_resp: u8[>..]&) -> bool {
    out_resp.clear();
    let fd = net::tcp_connect("127.0.0.1", port, 2000);
    guard fd > 0 else { return false; }
    defer net::tcp_close(fd);
    guard net::tcp_send(fd, req_wire) == req_wire.len else { return false; }
    var chunk: u8[4096] = [0; 4096];
    for _ in 64 {
        let n = net::tcp_recv_slice(fd, chunk[..], 400);
        if n <= 0 { break; }
        out_resp.append(chunk[..n]);
    }
    return out_resp.len > 0;
}

fn ws_dial_raw(
    port:       u16,
    route:      const u8[:],
    extra_hdrs: const u8[:],
    out_conn:   rt::WsConn&,
    out_status: i64&,
) -> bool {
    out_status = 0;
    let fd = net::tcp_connect("127.0.0.1", port, 2000);
    guard fd > 0 else { return false; }
    let req = str(
        "GET ", route, " HTTP/1.1\r\nHost: 127.0.0.1:", port,
        "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n",
        extra_hdrs, "\r\n",
    );
    guard net::tcp_send(fd, req[..]) == req.len else {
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
    if ok_c { out_status = code; }
    guard ok_c && code == 101 else {
        tr.close();
        return false;
    }
    out_conn.tr = tr;
    out_conn.ws = rt::new_websocket_session(true);
    out_conn.rx_buf.clear();
    if leftover.len > 0 { out_conn.rx_buf.append(leftover[..]); }
    out_conn.open = true;
    return true;
}

fn pump_daemon_steps(eng: kometa_daemon::PlayerEngine&, meta: kometa_ipc::HubMetaMsg&, n: i64, last_ver: u64&) {
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    var vis = kometa_ipc::DaemonVisPacket { .. };
    for _ in n {
        let _ = kometa_daemon::daemon_step_once(eng, meta, 10, last_ver, snap, vis);
        sleep_ms(4);
    }
}

fn setup_mock_plugin_dir(data_dir: const u8[:], id: const u8[:], cap_dev: const u8[:]) {
    let p_dir = str(data_dir, "/plugins");
    let s_dir = str(p_dir[..], "/sources");
    let m_dir = str(s_dir[..], "/", id);
    assert(make_dir(p_dir[..]));
    assert(make_dir(s_dir[..]));
    assert(make_dir(m_dir[..]));

    assert(write_file_atomic(str(m_dir[..], "/mock_plugin.exe")[..], "MZ"));
    assert(write_file_atomic(str(m_dir[..], "/mock_plugin")[..], "#!/bin/sh\n"));

    let mf_json = str(
        "{\"id\":\"", id, "\",\"name\":\"Mock Source\",\"version\":\"1.0.0\",\"abi\":\"kometa_source_v1\",",
        "\"entry_windows\":\"mock_plugin.exe\",\"entry_linux\":\"mock_plugin\",\"entry_macos\":\"mock_plugin\",",
        "\"attribution_label\":\"Powered by Mock\",\"attribution_url\":\"https://example.com\",",
        "\"capabilities\":[\"play\",\"pause\",\"next\",\"prev\",\"seek\",\"volume\",\"shuffle\",\"repeat\",\"queue\",\"toggle\",\"plugin_ui\"],",
        "\"policy\":{\"allow_dvr\":false,\"allow_record\":false,\"allow_restream\":false,\"allow_crossfade\":false,\"require_attribution\":true},",
        "\"settings_schema\":[",
        "{\"key\":\"api_key\",\"label\":\"API Key\",\"type\":\"secret\",\"required\":true,\"default\":\"\"},",
        "{\"key\":\"device_name\",\"label\":\"Device\",\"type\":\"string\",\"default\":\"Kometa\"},",
        "{\"key\":\"capture_device_id\",\"label\":\"Capture\",\"type\":\"capture_device\",\"default\":\"", cap_dev, "\"},",
        "{\"key\":\"quality\",\"label\":\"Quality\",\"type\":\"select\",\"default\":\"normal\",\"options\":[\"normal\",\"high\"]}",
        "]}\n",
    );
    assert(write_file_atomic(str(m_dir[..], "/manifest.json")[..], mf_json[..]));
}

fn test_csrf_tokens_and_plugin_ws_auth() {
    let dir = str(".lit/cache/daemon_sec_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));

    var api_tok:  u8[>..] = [];
    var plug_tok: u8[>..] = [];
    assert(kometa_ipc::random_token_hex(api_tok, 32) && api_tok.len == 64);
    assert(kometa_ipc::random_token_hex(plug_tok, 32) && plug_tok.len == 64);

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();
    var init_snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(init_snap);
    assert(qput(init_snap));
    kometa_daemon::daemon_publish_sidecars(eng);

    var hargs = kometa_daemon::HubArgs { port: 0, .. };
    kometa_ipc::ipc_set_text8(hargs.api_token, hargs.api_token_len, api_tok[..]);
    kometa_ipc::ipc_set_text8(hargs.plugin_token, hargs.plugin_token_len, plug_tok[..]);
    let tid = thread_spawn(kometa_daemon::hub_worker, hargs);
    var meta = qget<kometa_ipc::HubMetaMsg>();
    assert(meta.ready && meta.port > 0);
    let port = meta.port;

    var resp: u8[>..] = [];
    // 1. CSRF checks: non-loopback Host, Origin, and cross-site Sec-Fetch-Site rejected (403)
    assert(http_exchange(port, "GET /api/v1/state HTTP/1.1\r\nHost: evil.com\r\nConnection: close\r\n\r\n", resp));
    assert(find(resp[..], "HTTP/1.1 403") >= 0);

    assert(http_exchange(port, str("GET /api/v1/state HTTP/1.1\r\nHost: 127.0.0.1:", port, "\r\nOrigin: https://evil.com\r\nConnection: close\r\n\r\n")[..], resp));
    assert(find(resp[..], "HTTP/1.1 403") >= 0);

    assert(http_exchange(port, str("GET /api/v1/state HTTP/1.1\r\nHost: 127.0.0.1:", port, "\r\nSec-Fetch-Site: cross-site\r\nConnection: close\r\n\r\n")[..], resp));
    assert(find(resp[..], "HTTP/1.1 403") >= 0);

    assert(http_exchange(port, str("GET /api/v1/state HTTP/1.1\r\nHost: localhost:", port, "\r\nSec-Fetch-Site: none\r\nConnection: close\r\n\r\n")[..], resp));
    assert(find(resp[..], "HTTP/1.1 200") >= 0);

    assert(http_exchange(port, str("GET /api/v1/state HTTP/1.1\r\nHost: [::1]:", port, "\r\nConnection: close\r\n\r\n")[..], resp));
    assert(find(resp[..], "HTTP/1.1 200") >= 0);

    // 2. Mutating POSTs require constant-time X-Kometa-Token + Content-Type: application/json
    let body_vol = "{\"cmd\":\"volume\",\"f64\":0.55}";
    assert(http_exchange(port, str(
        "POST /api/v1/cmd HTTP/1.1\r\nHost: 127.0.0.1:", port,
        "\r\nContent-Type: application/json\r\nContent-Length: ", body_vol.len, "\r\nConnection: close\r\n\r\n", body_vol,
    )[..], resp));
    assert(find(resp[..], "HTTP/1.1 401") >= 0);

    assert(http_exchange(port, str(
        "POST /api/v1/cmd HTTP/1.1\r\nHost: 127.0.0.1:", port,
        "\r\nX-Kometa-Token: ", api_tok[..], "\r\nContent-Type: text/plain\r\nContent-Length: ", body_vol.len, "\r\nConnection: close\r\n\r\n", body_vol,
    )[..], resp));
    assert(find(resp[..], "HTTP/1.1 415") >= 0);

    assert(http_exchange(port, str(
        "POST /api/v1/sources/stop HTTP/1.1\r\nHost: 127.0.0.1:", port, "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    )[..], resp));
    assert(find(resp[..], "HTTP/1.1 401") >= 0);

    assert(http_exchange(port, str(
        "POST /api/v1/sources/stop HTTP/1.1\r\nHost: 127.0.0.1:", port,
        "\r\nX-Kometa-Token: ", api_tok[..], "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    )[..], resp));
    assert(find(resp[..], "HTTP/1.1 200") >= 0);

    // 3. WS command rejects without token; succeeds with X-Kometa-Token on upgrade
    var ws_unauth = rt::WsConn { .. };
    var st_code: i64 = 0;
    assert(ws_dial_raw(port, "/ws", "", ws_unauth, st_code));
    var op: u8      = 0;
    var pl: u8[>..] = [];
    assert(rt::ws_recv_frame(ws_unauth, op, pl, 1000) == 1);
    assert(rt::ws_send_text(ws_unauth, "{\"cmd\":\"volume\",\"f64\":0.11}"));
    assert(rt::ws_recv_frame(ws_unauth, op, pl, 1000) == 1);
    assert(find(pl[..], "unauthorized") >= 0);
    rt::ws_close(ws_unauth);

    var ws_auth = rt::WsConn { .. };
    assert(ws_dial_raw(port, "/ws", str("X-Kometa-Token: ", api_tok[..], "\r\n")[..], ws_auth, st_code));
    assert(rt::ws_recv_frame(ws_auth, op, pl, 1000) == 1);
    assert(rt::ws_send_text(ws_auth, body_vol));
    var last_ver = eng.state_ver;
    pump_daemon_steps(eng, meta, 12, last_ver);
    assert(eng.cfg.volume > 0.54 && eng.cfg.volume < 0.56);
    rt::ws_close(ws_auth);

    // 4. /ws/plugin requires Authorization: Bearer <plugin_token>
    var pws = rt::WsConn { .. };
    assert(!ws_dial_raw(port, "/ws/plugin", "", pws, st_code) && st_code == 401);
    assert(!ws_dial_raw(port, "/ws/plugin", "Authorization: Bearer wrong_token\r\n", pws, st_code) && st_code == 401);
    assert(ws_dial_raw(port, "/ws/plugin", str("Authorization: Bearer ", plug_tok[..], "\r\n")[..], pws, st_code));
    rt::ws_close(pws);

    // 5. kometa-ctl automatically reads token from private daemon.json
    assert(kometa_daemon::storage_write_daemon_json(dir[..], kometa_ipc::proc_pid(), port, api_tok[..]));
    defer kometa_ipc::lockfile_remove(dir[..]);
    var req = kometa_ctl::CtlRequest { .. };
    let args_vol: const u8[:][4] = ["--dir", dir[..], "vol", "68"];
    assert(kometa_ctl::parse_ctl_args(args_vol[..], req));
    var out_msg: u8[>..] = [];
    assert(kometa_ctl::ctl_execute(req, out_msg));
    pump_daemon_steps(eng, meta, 12, last_ver);
    assert(eng.cfg.volume > 0.67 && eng.cfg.volume < 0.69);

    assert(qput(kometa_ipc::HubStopMsg { stop: true }));
    assert(thread_wait(tid));
}

fn http_send_req(port: u16, req_wire: const u8[:]) -> i64 {
    let fd = net::tcp_connect("127.0.0.1", port, 2000);
    guard fd > 0 else { return -1; }
    guard net::tcp_send(fd, req_wire) == req_wire.len else {
        net::tcp_close(fd);
        return -1;
    }
    return fd;
}

fn http_finish_resp(fd: i64, out_resp: u8[>..]&) -> bool {
    out_resp.clear();
    guard fd > 0 else { return false; }
    defer net::tcp_close(fd);
    var chunk: u8[4096] = [0; 4096];
    for _ in 64 {
        let n = net::tcp_recv_slice(fd, chunk[..], 400);
        if n <= 0 { break; }
        out_resp.append(chunk[..n]);
    }
    return out_resp.len > 0;
}

fn test_sources_api_secret_masking_and_plugin_ui_bridge() {
    let dir = str(".lit/cache/daemon_src_api_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    setup_mock_plugin_dir(dir[..], "mocksrc", "");

    var api_tok:  u8[>..] = [];
    var plug_tok: u8[>..] = [];
    assert(kometa_ipc::random_token_hex(api_tok, 32));
    assert(kometa_ipc::random_token_hex(plug_tok, 32));

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();
    var init_snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(init_snap);
    assert(qput(init_snap));
    kometa_daemon::daemon_publish_sidecars(eng);
    eng.pub_sources_rev = eng.sources_rev;
    eng.pub_audio_devs_rev = eng.audio_devs_rev;

    var hargs = kometa_daemon::HubArgs { port: 0, .. };
    kometa_ipc::ipc_set_text8(hargs.api_token, hargs.api_token_len, api_tok[..]);
    kometa_ipc::ipc_set_text8(hargs.plugin_token, hargs.plugin_token_len, plug_tok[..]);
    let tid = thread_spawn(kometa_daemon::hub_worker, hargs);
    var meta = qget<kometa_ipc::HubMetaMsg>();
    assert(meta.ready && meta.port > 0);
    let port = meta.port;
    var last_ver = eng.state_ver;

    var resp: u8[>..] = [];
    // 1. Both /api/v1/devices and /api/v1/audio/devices respond 200 JSON
    assert(http_exchange(port, str("GET /api/v1/devices HTTP/1.1\r\nHost: 127.0.0.1:", port, "\r\nConnection: close\r\n\r\n")[..], resp));
    assert(find(resp[..], "HTTP/1.1 200") >= 0 && find(resp[..], "\"output_devices\"") >= 0 && find(resp[..], "\"capture_devices\"") >= 0);
    assert(http_exchange(port, str("GET /api/v1/audio/devices HTTP/1.1\r\nHost: 127.0.0.1:", port, "\r\nConnection: close\r\n\r\n")[..], resp));
    assert(find(resp[..], "HTTP/1.1 200") >= 0 && find(resp[..], "\"output_devices\"") >= 0);

    // 2. Save secret + device_name via POST /api/v1/sources/mocksrc/config; verify masked in GET /api/v1/sources
    let cfg_body1 = "{\"settings\":{\"api_key\":\"super_secret_999\",\"device_name\":\"StudioDeck\",\"quality\":\"high\"}}";
    let fd1 = http_send_req(port, str(
        "POST /api/v1/sources/mocksrc/config HTTP/1.1\r\nHost: 127.0.0.1:", port,
        "\r\nX-Kometa-Token: ", api_tok[..], "\r\nContent-Type: application/json\r\nContent-Length: ",
        cfg_body1.len, "\r\nConnection: close\r\n\r\n", cfg_body1,
    )[..]);
    assert(fd1 > 0);
    pump_daemon_steps(eng, meta, 12, last_ver);
    assert(http_finish_resp(fd1, resp) && find(resp[..], "HTTP/1.1 200") >= 0 && find(resp[..], "\"ok\":true") >= 0);

    assert(http_exchange(port, str("GET /api/v1/sources HTTP/1.1\r\nHost: 127.0.0.1:", port, "\r\nConnection: close\r\n\r\n")[..], resp));
    assert(find(resp[..], "HTTP/1.1 200") >= 0);
    assert(find(resp[..], "\"mocksrc\"") >= 0);
    assert(find(resp[..], "\"api_key\":\"********\"") >= 0);
    assert(find(resp[..], "super_secret_999") < 0);
    assert(find(resp[..], "\"device_name\":\"StudioDeck\"") >= 0);

    // 3. Re-saving with masked "********" preserves the stored secret on disk and in host_config
    let cfg_body2 = "{\"id\":\"mocksrc\",\"settings\":{\"api_key\":\"********\",\"device_name\":\"DeckTwo\"}}";
    let fd2 = http_send_req(port, str(
        "POST /api/v1/sources/config HTTP/1.1\r\nHost: 127.0.0.1:", port,
        "\r\nX-Kometa-Token: ", api_tok[..], "\r\nContent-Type: application/json\r\nContent-Length: ",
        cfg_body2.len, "\r\nConnection: close\r\n\r\n", cfg_body2,
    )[..]);
    assert(fd2 > 0);
    pump_daemon_steps(eng, meta, 12, last_ver);
    assert(http_finish_resp(fd2, resp) && find(resp[..], "HTTP/1.1 200") >= 0);

    let idx = kometa_daemon::sources_find_manifest_idx("mocksrc");
    assert(idx >= 0);
    var hcfg = kometa_ipc::HostConfigMsg { .. };
    assert(kometa_daemon::sources_build_host_config_msg(dir[..], "", idx, hcfg));
    var hc_js: u8[>..] = [];
    assert(kometa_ipc::host_config_to_json(hcfg, hc_js));
    assert(find(hc_js[..], "super_secret_999") >= 0 && find(hc_js[..], "DeckTwo") >= 0);

    // Secret log redaction scrubs both saved secret and plugin token
    var scrubbed: u8[>..] = [];
    let raw_log = str("auth bearer ", plug_tok[..], " key=super_secret_999 ok");
    kometa_daemon::sources_redact_log(idx, raw_log[..], plug_tok[..], scrubbed);
    assert(find(scrubbed[..], "super_secret_999") < 0 && find(scrubbed[..], plug_tok[..]) < 0);
    assert(find(scrubbed[..], "[REDACTED]") >= 0);

    // 4. Connect TUI /ws and plugin /ws/plugin; test plugin_hello/state/ui forwarding & host action
    var tui_ws = rt::WsConn { .. };
    var p_ws = rt::WsConn { .. };
    var st_c: i64 = 0;
    assert(ws_dial_raw(port, "/ws", str("X-Kometa-Token: ", api_tok[..], "\r\n")[..], tui_ws, st_c));
    assert(ws_dial_raw(port, "/ws/plugin", str("Authorization: Bearer ", plug_tok[..], "\r\n")[..], p_ws, st_c));

    var op: u8      = 0;
    var pl: u8[>..] = [];
    assert(rt::ws_recv_frame(tui_ws, op, pl, 1000) == 1);

    let act_body = "{\"action\":\"activate\"}";
    assert(http_exchange(port, str(
        "POST /api/v1/sources/mocksrc/action HTTP/1.1\r\nHost: 127.0.0.1:", port,
        "\r\nX-Kometa-Token: ", api_tok[..], "\r\nContent-Type: application/json\r\nContent-Length: ",
        act_body.len, "\r\nConnection: close\r\n\r\n", act_body,
    )[..], resp));
    assert(find(resp[..], "HTTP/1.1 200") >= 0);
    pump_daemon_steps(eng, meta, 10, last_ver);
    assert(eng.ext.active);

    let hello_js = "{\"type\":\"plugin_hello\",\"id\":\"mocksrc\",\"target_pid\":0,\"audio_badge\":\"Mock 44kHz\",\"policy\":{\"allow_dvr\":false,\"allow_record\":false,\"allow_restream\":false,\"allow_crossfade\":false,\"require_attribution\":true}}";
    assert(rt::ws_send_text(p_ws, hello_js));
    let state_js = "{\"type\":\"plugin_state\",\"id\":\"mocksrc\",\"connected\":true,\"logged_in\":true,\"is_active\":true,\"status\":\"playing\",\"title\":\"External Track\",\"artist\":\"External Artist\",\"album\":\"External Album\",\"duration_ms\":180000,\"position_ms\":12000,\"speed\":1.0,\"volume\":80,\"shuffle\":true,\"repeat\":\"track\",\"available_actions\":[\"play\",\"pause\",\"next\",\"prev\",\"seek\",\"volume\",\"shuffle\",\"repeat\"]}";
    assert(rt::ws_send_text(p_ws, state_js));
    let pui_js = "{\"type\":\"plugin_ui\",\"id\":\"mocksrc\",\"revision\":3,\"root\":{\"kind\":\"col\",\"children\":[{\"kind\":\"button\",\"id\":\"pair_btn\",\"label\":\"Pair\"}]}}";
    assert(rt::ws_send_text(p_ws, pui_js));

    pump_daemon_steps(eng, meta, 14, last_ver);

    // Plugin receives host_config and host_command activate
    var got_hcfg = false;
    var got_hcmd = false;
    for _ in 6 {
        if rt::ws_recv_frame(p_ws, op, pl, 500) != 1 { break; }
        if find(pl[..], "\"host_config\"") >= 0 { got_hcfg = true; }
        if find(pl[..], "\"host_command\"") >= 0 { got_hcmd = true; }
        if got_hcfg && got_hcmd { break; }
    }
    assert(got_hcfg && got_hcmd);

    // TUI /ws receives forwarded plugin_ui JSON and ext_active snapshot
    var got_pui = false;
    var got_ext_snap = false;
    for _ in 8 {
        if rt::ws_recv_frame(tui_ws, op, pl, 500) != 1 { break; }
        if find(pl[..], "\"plugin_ui\"") >= 0 && find(pl[..], "pair_btn") >= 0 { got_pui = true; }
        if find(pl[..], "\"ext_active\":true") >= 0 && find(pl[..], "External Track") >= 0 { got_ext_snap = true; }
        if got_pui && got_ext_snap { break; }
    }
    assert(got_pui && got_ext_snap);

    // Dispatch UI action through HTTP -> engine -> /ws/plugin
    let uia_body = "{\"id\":\"pair_btn\",\"action\":\"click\"}";
    assert(http_exchange(port, str(
        "POST /api/v1/sources/mocksrc/action HTTP/1.1\r\nHost: 127.0.0.1:", port,
        "\r\nX-Kometa-Token: ", api_tok[..], "\r\nContent-Type: application/json\r\nContent-Length: ",
        uia_body.len, "\r\nConnection: close\r\n\r\n", uia_body,
    )[..], resp));
    pump_daemon_steps(eng, meta, 10, last_ver);
    assert(rt::ws_recv_frame(p_ws, op, pl, 500) == 1 && find(pl[..], "\"host_ui_action\"") >= 0 && find(pl[..], "pair_btn") >= 0);

    rt::ws_close(p_ws);
    rt::ws_close(tui_ws);
    assert(qput(kometa_ipc::HubStopMsg { stop: true }));
    assert(thread_wait(tid));
}

fn drain_outbound_msgs(out_count: i64&, last_json: u8[>..]&) {
    out_count = 0;
    last_json.clear();
    loop {
        let m, ok = qpoll<kometa_ipc::PluginHostOutboundMsg>();
        if !ok { break; }
        out_count += 1;
        last_json.clear();
        last_json.append(kometa_ipc::ipc_text(m.data, m.len));
    }
}

fn test_policy_lockouts_smtc_and_capture_fallback() {
    let dir = str(".lit/cache/daemon_policy_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    setup_mock_plugin_dir(dir[..], "locksrc", "__nonexistent_capture_endpoint__");

    var ign_cnt: i64     = 0;
    var ign_js:  u8[>..] = [];
    drain_outbound_msgs(ign_cnt, ign_js);

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    // Seed local generator + DVR buffer so we can verify DVR is zeroed on external activation.
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd {
        kind: kometa_ipc::DaemonCmdKind.GeneratorStart, arg_u8: 0, arg_f64: 440.0, arg_f64_b: -6.0, ..
    }));
    var changed = false;
    for _ in 40 {
        let _ = eng.step_tick(50, changed);
    }
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.dvr_secs >= 1);

    // Activate external source with nonexistent capture device -> falls back cleanly to CONTROL_ONLY + notice
    var act_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SourceActivate, .. };
    kometa_ipc::ipc_set_text16(act_c.text, act_c.text_len, "locksrc");
    assert(eng.apply_cmd(act_c));
    let hello = kometa_ipc::PluginHelloMsg {
        id:              ['l', 'o', 'c', 'k', 's', 'r', 'c', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        id_len:          7,
        target_pid:      0,
        has_policy:      true,
        allow_dvr:       false,
        allow_record:    false,
        allow_restream:  false,
        allow_crossfade: false,
        require_attrib:  true,
        ..
    };
    kometa_daemon::engine_handle_plugin_hello(eng, hello);
    drain_outbound_msgs(ign_cnt, ign_js);

    eng.export_snapshot(snap);
    assert(snap.ext_active && snap.dvr_secs == 0);
    assert(snap.policy_no_dvr && snap.policy_no_record && snap.policy_no_restream && snap.policy_no_crossfade);
    assert(snap.ext_route_mode == kometa_ipc::EXT_ROUTE_CONTROL_ONLY);
    assert(snap.ext_notice_len > 0);

    // Step tick does NOT write audio into DVR when policy_no_dvr is active
    for _ in 10 {
        let _ = eng.step_tick(25, changed);
    }
    eng.export_snapshot(snap);
    assert(snap.dvr_secs == 0);

    // Policy lockouts reject RecordToggle, SaveClip, SetCrossfade (>0), DeckCueUri, DeckSwap
    assert(!eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, arg_i64: 1, .. }));
    assert(!eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SaveClip, arg_i64: 5, .. }));
    assert(!eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfade, arg_i64: 1000, .. }));
    var cue_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckCueUri, .. };
    kometa_ipc::ipc_set_text16(cue_c.text, cue_c.text_len, "local.wav");
    assert(!eng.apply_cmd(cue_c));
    assert(!eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckSwap, .. }));

    // Push plugin_state and verify SMTC display fields + event translation under ext_active
    var pst = kometa_ipc::PluginStateMsg {
        connected:         true, logged_in: true, is_active: true,
        status:            kometa_ipc::PLUGIN_STATUS_PLAYING,
        duration_ms:       210000, position_ms: 45000, speed: 1.0, volume: 75,
        shuffle:           true, repeat: kometa_ipc::PLUGIN_REPEAT_CONTEXT,
        available_actions: kometa_ipc::PLUGIN_ACT_PLAY | kometa_ipc::PLUGIN_ACT_PAUSE | kometa_ipc::PLUGIN_ACT_SEEK,
        ..
    };
    kometa_ipc::ipc_set_text8(pst.id, pst.id_len, "locksrc");
    kometa_ipc::ipc_set_text8(pst.title, pst.title_len, "Cloud Song");
    kometa_ipc::ipc_set_text8(pst.artist, pst.artist_len, "Cloud Artist");
    kometa_ipc::ipc_set_text8(pst.album, pst.album_len, "Cloud Album");
    kometa_daemon::engine_handle_plugin_state(eng, pst);

    var t:      u8[>..] = [];
    var a:      u8[>..] = [];
    var al:     u8[>..] = [];
    var pos_ms: u64     = 0;
    var dur_ms: u64     = 0;
    var shuf = false;
    var rep = smtc::SmtcRepeatMode.Off;
    var rate: f64 = 1.0;
    kometa_daemon::smtc_display_fields(eng, t, a, al, pos_ms, dur_ms, shuf, rep, rate);
    assert(t[..] == "Cloud Song" && a[..] == "Cloud Artist" && al[..] == "Cloud Album");
    assert(dur_ms == 210000 && pos_ms >= 45000 && shuf && rep == smtc::SmtcRepeatMode.List);

    var scmd = kometa_ipc::DaemonCmd { .. };
    let ev_next = smtc::SmtcEvent { kind: smtc::SmtcEventKind.Button, button: smtc::SmtcButton.Next, .. };
    assert(kometa_daemon::smtc_event_to_cmd(ev_next, true, scmd));
    assert(eng.apply_cmd(scmd));
    var out_cnt: i64     = 0;
    var out_js:  u8[>..] = [];
    drain_outbound_msgs(out_cnt, out_js);
    assert(out_cnt == 1 && find(out_js[..], "\"next\"") >= 0);

    let ev_rep = smtc::SmtcEvent { kind: smtc::SmtcEventKind.SetRepeat, repeat: smtc::SmtcRepeatMode.Track, .. };
    assert(kometa_daemon::smtc_event_to_cmd(ev_rep, true, scmd));
    assert(scmd.kind == kometa_ipc::DaemonCmdKind.SetRepeat && scmd.arg_u8 == kometa_ipc::PLUGIN_REPEAT_TRACK);
    assert(eng.apply_cmd(scmd));
    drain_outbound_msgs(out_cnt, out_js);
    assert(out_cnt == 1 && find(out_js[..], "\"set_repeat\"") >= 0);
}

fn test_safe_playlist_new_and_adaptive_eq() {
    let dir = str(".lit/cache/daemon_pl_eq_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    // Queue safety: PlaylistNew & PlaylistNewPreserve do not clear active queue
    for i in 3 {
        var add_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
        kometa_ipc::ipc_set_text16(add_c.text, add_c.text_len, str("song_", i, ".mp3")[..]);
        assert(eng.apply_cmd(add_c));
    }
    var pl_new = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistNew, .. };
    kometa_ipc::ipc_set_text16(pl_new.text, pl_new.text_len, "NewEmpty");
    assert(eng.apply_cmd(pl_new));
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.queue_count == 3);

    // Adaptive EQ presets keep active Graphic-15 mode and enforce safe preamp ceiling
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetAutoPreamp, arg_bool: true, .. }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetMode, arg_u8: 2, .. }));
    var warm_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqLoadPreset, .. };
    kometa_ipc::ipc_set_text16(warm_c.text, warm_c.text_len, "Warm");
    assert(eng.apply_cmd(warm_c));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 2 && snap.eq_band_count == 15);
    assert(snap.eq_preamp_db <= eng.eq.safe_preset_preamp_db() + 0.001);
}

fn main() {
    test_csrf_tokens_and_plugin_ws_auth();
    test_sources_api_secret_masking_and_plugin_ui_bridge();
    test_policy_lockouts_smtc_and_capture_fallback();
    test_safe_playlist_new_and_adaptive_eq();
    print("daemon source policy tests ok\n");
}
