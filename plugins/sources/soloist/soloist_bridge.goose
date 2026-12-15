// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Dual-WebSocket runtime bridge and supervisor pump for `kometa-soloist`.
namespace kometa_soloist;

import std;
import os;
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace core = wing_core;
namespace net = wing_net;
namespace rfc = wing_rfc;
namespace rt = wing_realtime;
namespace wcli = wing_client;

fn soloist_ws_complete_upgrade(
    tr:          net::Transport,
    host:        const u8[:],
    target:      const u8[:],
    timeout_ms:  u32,
    out_conn:    rt::WsConn&,
    auth_header: const u8[:],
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
    guard wcli::build_ws_client_upgrade_wire(host, target, client_key[..], auth_header, "", req_wire) else {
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

fn ws_dial_loopback(
    host:       const u8[:],
    port:       u16,
    path:       const u8[:],
    auth_token: const u8[:],
    out_conn:   rt::WsConn&,
) -> bool {
    guard port > 0 && host.len > 0 else { return false; }
    let dial_host = if eq_ascii_ci(host, "localhost") { "127.0.0.1" } else { host };
    let fd = net::tcp_connect(dial_host, port, SOLOIST_WS_CONNECT_TIMEOUT_MS as u32);
    guard fd > 0 else { return false; }
    let tr = net::Transport.Tcp { fd: fd };

    var host_hdr: u8[>..] = [];
    if host == "::1" {
        format(host_hdr, "[::1]:", port);
    } else {
        format(host_hdr, host, ":", port);
    }
    var auth_hdr: u8[>..] = [];
    if auth_token.len > 0 {
        format(auth_hdr, "Bearer ", auth_token);
    }
    let req_path = if path.len > 0 { path } else { "/" };
    guard soloist_ws_complete_upgrade(
        tr,
        host_hdr[..],
        req_path,
        SOLOIST_WS_CONNECT_TIMEOUT_MS as u32,
        out_conn,
        auth_hdr[..],
    ) else {
        return false;
    }
    return true;
}

fn ws_send_batch(conn: rt::WsConn&, batch: const SoloistCmdBatch&) -> bool {
    guard conn.open else { return false; }
    for i in batch.count {
        if !rt::ws_send_text(conn, out_frame_slice(batch.frames[i])) {
            rt::ws_close(conn);
            return false;
        }
    }
    return true;
}

fn flush_host_outbound(st: SoloistPluginState&, host_conn: rt::WsConn&, buf: u8[>..]&) -> bool {
    guard host_conn.open else { return false; }
    if st.hello_dirty {
        if encode_plugin_hello(st, buf) && !rt::ws_send_text(host_conn, buf[..]) {
            rt::ws_close(host_conn);
            st.connected_host = false;
            return false;
        }
        st.hello_dirty = false;
    }
    if st.state_dirty {
        if encode_plugin_state(st, buf) && !rt::ws_send_text(host_conn, buf[..]) {
            rt::ws_close(host_conn);
            st.connected_host = false;
            return false;
        }
        st.state_dirty = false;
    }
    if st.queue_dirty {
        if encode_plugin_queue(st, buf) && !rt::ws_send_text(host_conn, buf[..]) {
            rt::ws_close(host_conn);
            st.connected_host = false;
            return false;
        }
        st.queue_dirty = false;
    }
    if st.error_dirty {
        if encode_plugin_error(st.error_code[..], st.error_message[..], st.error_url[..], st.cfg.api_key[..], buf) &&
            !rt::ws_send_text(host_conn, buf[..]) {
            rt::ws_close(host_conn);
            st.connected_host = false;
            return false;
        }
        st.error_dirty = false;
    }
    if st.ui_dirty {
        if encode_plugin_ui(st, buf) && !rt::ws_send_text(host_conn, buf[..]) {
            rt::ws_close(host_conn);
            st.connected_host = false;
            return false;
        }
        st.ui_dirty = false;
    }
    return true;
}

fn handle_ws_poll_rc(conn: rt::WsConn&, rc: i32, op: u8) -> i32 {
    if rc == 1 {
        if op == rfc::WS_OPCODE_TEXT { return 1; }
        if op == rfc::WS_OPCODE_CLOSE {
            rt::ws_close(conn);
            return -1;
        }
        return 0;
    }
    if rc == 0 || (rc < 0 && rc != -2) {
        rt::ws_close(conn);
        return -1;
    }
    return 0;
}

fn pump_soloist_supervisor(
    st:           SoloistPluginState&,
    soloist_conn: rt::WsConn&,
    pair_once:    bool,
    has_host:     bool,
) -> bool {
    if st.sup.is_running() {
        var prev_badge: u8[>..] = [];
        prev_badge.append(st.sup.audio_badge[..]);
        let prev_hint = st.sup.pairing_hint;
        st.sup.poll_logs(st.cfg.api_key[..]);
        if prev_badge[..] != st.sup.audio_badge[..] {
            st.hello_dirty = true;
            st.state_dirty = true;
            st.mark_ui_dirty();
        } else if prev_hint != st.sup.pairing_hint {
            st.state_dirty = true;
            st.mark_ui_dirty();
        }

        if st.sup.poll_exit(st.cfg.api_key[..]) {
            if soloist_conn.open { rt::ws_close(soloist_conn); }
            st.connected_soloist = false;
            st.is_active = false;
            st.status = SOLOIST_STATUS_STOPPED;
            st.state_dirty = true;
            st.mark_ui_dirty();

            if st.sup.status == SupervisorStatus.ExpiredBuild {
                st.expired_build = true;
                st.set_plugin_error("expired_build", st.sup.last_error[..], st.sup.action_url[..]);
            } else if st.sup.status == SupervisorStatus.Stopped {
                st.pairing_required = false;
                st.pending_pair = false;
                st.clear_plugin_error();
                if pair_once && !has_host { return false; }
                st.respawn_needed = true;
                st.next_spawn_ns = 0;
            } else {
                st.logged_in = false;
                if st.sup.pairing_hint { st.pairing_required = true; }
                let code = if st.sup.pairing_hint { "pairing_required" } else { "child_exited" };
                st.set_plugin_error(code, st.sup.last_error[..], st.sup.action_url[..]);
                st.next_spawn_ns = clock_ns() + SOLOIST_RESPAWN_BACKOFF_NS;
                if pair_once && !has_host { return false; }
            }
        }
    }

    if st.respawn_needed {
        if soloist_conn.open { rt::ws_close(soloist_conn); }
        st.connected_soloist = false;
        st.logged_in = false;
        st.is_active = false;
        st.status = SOLOIST_STATUS_STOPPED;
        st.sup.terminate();
        st.respawn_needed = false;
        st.next_spawn_ns = 0;
        st.state_dirty = true;
        st.mark_ui_dirty();
    }

    let want_spawn = st.configured && !st.expired_build && !st.sup.is_running() && (st.pending_pair || !st.pairing_required);
    if want_spawn && clock_ns() >= st.next_spawn_ns {
        let do_pair = st.pending_pair;
        st.pending_pair = false;
        if st.sup.spawn(st.cfg, do_pair) {
            st.hello_dirty = true;
            st.state_dirty = true;
            st.mark_ui_dirty();
        } else {
            st.set_plugin_error("spawn_failed", st.sup.last_error[..], st.sup.action_url[..]);
            st.next_spawn_ns = clock_ns() + SOLOIST_RESPAWN_BACKOFF_NS;
            if pair_once && !has_host { return false; }
        }
    }

    if st.sup.is_running() && !st.sup.pair_mode && !st.sup.ws_ready {
        let _ = st.sup.read_ws_endpoint();
    }
    return true;
}

// Runs the dual-WS bridge (`host_ws_url` <-> supervised Soloist process WS) until `host_shutdown`
// or completion of standalone `--pair` mode.
fn run_soloist_plugin(
    host_ws_url:  const u8[:],
    plugin_token: const u8[:],
    initial_cfg:  const SoloistConfig&,
    pair_once:    bool = false,
) -> i32 {
    let _ = net::tcp_init();
    var st = SoloistPluginState { .. };
    st.cfg = initial_cfg;
    bounded_set_trunc(st.env_data_dir, initial_cfg.data_dir[..]);
    st.recompute_configured();
    st.pending_pair = pair_once;
    if pair_once { st.pairing_required = true; }

    var host_addr: u8[>..] = [];
    var host_port: u16     = 0;
    var host_path: u8[>..] = [];
    let has_host = host_ws_url.len > 0;
    if has_host {
        guard parse_ws_url(host_ws_url, host_addr, host_port, host_path) else {
            return 2;
        }
    }

    var host_conn = rt::WsConn { .. };
    var soloist_conn = rt::WsConn { .. };
    defer {
        if soloist_conn.open { rt::ws_close(soloist_conn); }
        if host_conn.open { rt::ws_close(host_conn); }
        st.sup.terminate();
    };

    var op:      u8      = 0;
    var payload: u8[>..] = [];
    var out_buf: u8[>..] = [];
    var batch = SoloistCmdBatch { .. };
    var next_host_dial_ns: i64 = 0;
    var next_sol_dial_ns:  i64 = 0;

    while !st.shutdown_requested {
        let now = clock_ns();
        if has_host && !host_conn.open && now >= next_host_dial_ns {
            if ws_dial_loopback(host_addr[..], host_port, host_path[..], plugin_token, host_conn) {
                st.connected_host = true;
                st.hello_dirty = true;
                st.state_dirty = true;
                st.mark_ui_dirty();
            } else {
                st.connected_host = false;
                next_host_dial_ns = now + 500000000;
            }
        }

        if host_conn.open {
            let rc = rt::ws_recv_frame(host_conn, op, payload, SOLOIST_WS_POLL_MS as u32);
            let pr = handle_ws_poll_rc(host_conn, rc, op);
            if pr == 1 {
                if apply_host_ws_message(st, payload[..], batch) && batch.count > 0 {
                    let _ = ws_send_batch(soloist_conn, batch);
                }
                if st.shutdown_requested { break; }
            } else if pr < 0 {
                st.connected_host = false;
                next_host_dial_ns = clock_ns() + 500000000;
            }
        }

        if !pump_soloist_supervisor(st, soloist_conn, pair_once, has_host) {
            return if st.sup.status == SupervisorStatus.Failed || st.expired_build { 1 } else { 0 };
        }

        if st.sup.is_running() && !st.sup.pair_mode && st.sup.ws_ready {
            if !soloist_conn.open && clock_ns() >= next_sol_dial_ns {
                if ws_dial_loopback(st.sup.ws_addr[..], st.sup.ws_port, "/", "", soloist_conn) {
                    st.connected_soloist = true;
                    st.clear_plugin_error();
                    st.hello_dirty = true;
                    st.state_dirty = true;
                    st.mark_ui_dirty();
                    let _ = rt::ws_send_text(soloist_conn, "{\"type\":\"command\",\"command\":\"get_state\"}");
                    let _ = rt::ws_send_text(soloist_conn, "{\"type\":\"command\",\"command\":\"get_queue\"}");
                } else {
                    next_sol_dial_ns = clock_ns() + 250000000;
                }
            }
            if soloist_conn.open {
                let rc2 = rt::ws_recv_frame(soloist_conn, op, payload, SOLOIST_WS_POLL_MS as u32);
                let pr2 = handle_ws_poll_rc(soloist_conn, rc2, op);
                if pr2 == 1 {
                    let _ = soloist_ws_apply_event(st, payload[..]);
                } else if pr2 < 0 {
                    st.connected_soloist = false;
                    st.is_active = false;
                    st.status = SOLOIST_STATUS_STOPPED;
                    st.state_dirty = true;
                    st.mark_ui_dirty();
                    next_sol_dial_ns = clock_ns() + 250000000;
                }
            }
        }

        if host_conn.open {
            let _ = flush_host_outbound(st, host_conn, out_buf);
        }
        if !host_conn.open && !soloist_conn.open {
            sleep_ms(SOLOIST_WS_POLL_MS);
        }
    }
    return 0;
}
