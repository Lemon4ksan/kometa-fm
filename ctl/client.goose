// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

namespace kometa_ctl;

import std;
import kometa_ipc from "../ipc";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace core = wing_core;
namespace net = wing_net;

fn ctl_parse_http_status(head: const u8[:]) -> i64, bool {
    guard head.len >= 12 else { return 0, false; }
    guard starts_with(head, "HTTP/1.") else { return 0, false; }
    var sp = find(head, " ");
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

fn ctl_http_exchange(
    port:       u16,
    req_wire:   const u8[:],
    out_status: i64&,
    out_body:   u8[>..]&,
) -> bool {
    out_status = 0;
    out_body.clear();
    let fd = net::tcp_connect("127.0.0.1", port, 2000);
    guard fd > 0 else { return false; }
    defer net::tcp_close(fd);
    guard net::tcp_send(fd, req_wire) == req_wire.len else { return false; }

    var raw:   u8[>..]  = [];
    var chunk: u8[4096] = [0; 4096];
    for _ in 64 {
        let n = net::tcp_recv_slice(fd, chunk[..], 2000);
        if n <= 0 { break; }
        raw.append(chunk[..n]);
        if raw.len >= 262144 { break; }
    }
    let hdr_end = core::fast_find_crlfcrlf(raw[..]);
    guard hdr_end > 0 else { return false; }
    let code, ok_c = ctl_parse_http_status(raw[..hdr_end]);
    guard ok_c else { return false; }
    out_status = code;
    if hdr_end + 4 < raw.len {
        out_body.append(raw[(hdr_end + 4)..]);
    }
    return true;
}

fn ctl_resolve_port(req: const CtlRequest&) -> u16, bool {
    if req.port > 0 { return req.port, true; }
    var ddir: u8[>..] = [];
    let ov = kometa_ipc::ipc_text(req.dir_override, req.dir_len);
    guard kometa_ipc::resolve_data_dir(ov, ddir) else { return 0, false; }
    var pid:  u64 = 0;
    var port: u16 = 0;
    guard kometa_ipc::lockfile_read(ddir[..], pid, port) && port > 0 else { return 0, false; }
    return port, true;
}

fn ctl_append_mmss(ms: u64, out: u8[>..]&) {
    let total_s = ms / 1000;
    let mins = total_s / 60;
    let secs = total_s % 60;
    if mins < 10 { out.push('0'); }
    out.append(str(mins, ":"));
    if secs < 10 { out.push('0'); }
    out.append(str(secs));
}

fn ctl_format_status(snap: const kometa_ipc::DaemonStateSnapshot&, out: u8[>..]&) {
    out.clear();
    let st = if !snap.playing { "stopped" } else if snap.paused { "paused" } else { "playing" };
    let track = if snap.icy_title_len > 0 {
        kometa_ipc::ipc_text(snap.icy_title, snap.icy_title_len)
    } else if snap.title_len > 0 {
        kometa_ipc::ipc_text(snap.title, snap.title_len)
    } else if snap.uri_len > 0 {
        kometa_ipc::ipc_text(snap.uri, snap.uri_len)
    } else {
        "(idle)"
    };
    let vol_pct = (snap.volume * 100.0 + 0.5) as! i64;
    let rate_cent = (snap.playback_rate * 100.0 + 0.5) as! i64;
    let rate_w = rate_cent / 100;
    let rate_f = rate_cent % 100;
    let eq_lbl = if snap.eq_bypass {
        "bypass"
    } else if snap.eq_preset_len > 0 {
        kometa_ipc::ipc_text(snap.eq_preset, snap.eq_preset_len)
    } else {
        "flat"
    };
    out.append(str("[", st, "] ", track, " | "));
    ctl_append_mmss(snap.position_ms, out);
    out.push('/');
    ctl_append_mmss(snap.duration_ms, out);
    out.append(str(" | vol=", vol_pct, "% | rate=", rate_w, "."));
    if rate_f < 10 { out.push('0'); }
    out.append(str(rate_f, "x | eq=", eq_lbl));
    if snap.recording {
        out.append(str(" | REC ", snap.rec_ms / 1000, "s"));
    } else if snap.dvr_secs > 0 {
        out.append(str(" | dvr=", snap.dvr_secs, "s"));
    }
    if snap.clip_count > 0 {
        out.append(str(" | clips=", snap.clip_count));
    }
    if snap.cued_active {
        out.append(str(" | cue=", kometa_ipc::ipc_text(snap.cued_title, snap.cued_title_len)));
    }
    if snap.reconnecting { out.append(" | RECONN"); }
    if snap.last_error_len > 0 {
        out.append(str(" | err=", kometa_ipc::ipc_text(snap.last_error, snap.last_error_len)));
    }
}

// Executes a parsed `CtlRequest` against `kometa-d` over loopback HTTP/1.1.
// Example: `status` queries `GET /api/v1/state`; `vol 72` posts `POST /api/v1/cmd`.
fn ctl_execute(req: const CtlRequest&, out_msg: u8[>..]&) -> bool {
    out_msg.clear();
    let port, ok_p = ctl_resolve_port(req);
    guard ok_p else {
        out_msg.append("daemon is not running");
        return false;
    }

    var status: i64     = 0;
    var body:   u8[>..] = [];
    if req.action == CtlAction.Status {
        let req_wire = str("GET ", kometa_ipc::API_ROUTE_STATE, " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        guard ctl_http_exchange(port, req_wire[..], status, body) && status == 200 else {
            out_msg.append("failed to query daemon state");
            return false;
        }
        var snap = kometa_ipc::DaemonStateSnapshot { .. };
        guard kometa_ipc::snapshot_from_json(body[..], snap) else {
            out_msg.append("invalid state JSON");
            return false;
        }
        ctl_format_status(snap, out_msg);
        return true;
    }

    guard req.action == CtlAction.SendCmd else {
        out_msg.append("invalid request");
        return false;
    }
    var json_cmd: u8[>..] = [];
    guard kometa_ipc::cmd_to_json(req.cmd, json_cmd) else {
        out_msg.append("failed to encode command");
        return false;
    }
    let post_wire = str(
        "POST ",
        kometa_ipc::API_ROUTE_CMD,
        " HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: ",
        json_cmd.len,
        "\r\nConnection: close\r\n\r\n",
        json_cmd[..],
    );
    guard ctl_http_exchange(port, post_wire[..], status, body) && status == 200 else {
        out_msg.append("daemon rejected command");
        return false;
    }
    out_msg.append(str("ok ", kometa_ipc::cmd_kind_name(req.cmd.kind)));
    return true;
}
