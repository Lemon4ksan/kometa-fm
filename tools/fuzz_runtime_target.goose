// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Hostile fuzz target for runtime control-plane & UI parsers (`kometa_tui`,
// `kometa_soloist`, `kometa_daemon`) built with `goose-wing`.
import std;
import os;
import json;
import binary;
import loon from "nicodes/loon@v0.7.1";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import smtc from "github.com/Lemon4ksan/goose-smtc@v0.1.0";
import kometa from "..";
import audio from "github.com/Lemon4ksan/goose-audio@v0.1.0";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";
import kometa_tui from "../tui";
import kometa_daemon from "../daemon";
import kometa_soloist from "../plugins/sources/soloist";

const KIND_TUI_EEL:         u8  = 0;
const KIND_TUI_MILK:        u8  = 1;
const KIND_TUI_URI_MARQUEE: u8  = 2;
const KIND_SOLOIST_WS:      u8  = 3;
const KIND_DAEMON_HTTP:     u8  = 4;
const MAX_BATCH_COUNT:      i64 = 4096;

// Module globals keep `--debug` stack frames small across deep preset/UI structs.
var g_eel = kometa_tui::EelProgram { .. };
var g_milk = kometa_tui::MilkPreset { .. };
var g_eel_vars: f64[64] = [0.0; 64];
var g_solo = kometa_soloist::SoloistPluginState { .. };
var g_solo_batch = kometa_soloist::SoloistCmdBatch { .. };
var g_cmd = kometa_ipc::DaemonCmd { .. };
var g_loc_buf: u8[512] = [0; 512];
var g_out:     u8[>..] = [];
var g_out2:    u8[>..] = [];
var g_batch:   u8[>..] = [];

fn rt_read_u32(buf: const u8[:], pos: i64&) -> u32, bool {
    guard pos >= 0 && buf.len >= 4 && pos <= buf.len - 4 else {
        return 0, false;
    }
    let b0: u32 = buf[pos];
    let b1: u32 = buf[pos + 1];
    let b2: u32 = buf[pos + 2];
    let b3: u32 = buf[pos + 3];
    pos += 4;
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24), true;
}

fn fuzz_tui_eel(payload: const u8[:]) {
    g_eel = kometa_tui::EelProgram { .. };
    if kometa_tui::eel_compile(payload, g_eel) {
        for i in 64 { g_eel_vars[i] = 0.0; }
        g_eel_vars[1] = 1.0;
        g_eel_vars[3] = 0.75;
        kometa_tui::eel_eval(g_eel, g_eel_vars[..]);
    }
}

fn fuzz_tui_milk(payload: const u8[:]) {
    g_milk = kometa_tui::MilkPreset { .. };
    if kometa_tui::milk_parse_preset(payload, g_milk) {
        for i in 64 { g_eel_vars[i] = 0.0; }
        g_eel_vars[3] = 0.8;
        kometa_tui::eel_eval(g_milk.per_frame_init, g_eel_vars[..]);
        kometa_tui::eel_eval(g_milk.per_frame, g_eel_vars[..]);
        kometa_tui::eel_eval(g_milk.per_pixel, g_eel_vars[..]);
    }
}

fn fuzz_tui_uri_marquee(payload: const u8[:]) {
    g_out.clear();
    kometa_tui::tui_clean_dropped_uri(payload, g_out);
    let widths: i64[3] = [1, 8, 24];
    let ticks:  u64[3] = [0, 20, 120];
    for w in widths {
        for t in ticks {
            kometa_tui::tui_marquee_window(payload, w, t, 0, g_out2);
        }
    }
}

fn fuzz_soloist_ws(payload: const u8[:]) {
    g_out.clear();
    g_out2.clear();
    var port: u16 = 0;
    let _ = kometa_soloist::parse_ws_url(payload, g_out, port, g_out2);

    g_solo = kometa_soloist::SoloistPluginState { .. };
    g_solo_batch = kometa_soloist::SoloistCmdBatch { .. };
    let _ = kometa_soloist::apply_host_ws_message(g_solo, payload, g_solo_batch);
    let _ = kometa_soloist::soloist_ws_apply_event(g_solo, payload);
}

fn fuzz_daemon_http(payload: const u8[:]) {
    let _, _ = kometa_daemon::hub_parse_http_req(payload);
    let _ = kometa_daemon::hub_parse_preset_post(payload, g_cmd);
    let _ = kometa_daemon::hub_parse_playlist_post(payload, g_cmd);
    let _ = kometa_daemon::hub_parse_source_action_post("soloist", payload, g_cmd);

    var hdr_end: i64  = 0;
    var metaint: i64  = 0;
    var is_icy:  bool = false;
    var status:  i32  = 0;
    var loc_len: u16  = 0;
    let _, _ = kometa_daemon::ingest_parse_http_head(
        payload, hdr_end, metaint, is_icy, status, g_loc_buf[..], loc_len,
    );
}

fn rt_dispatch_record(kind: u8, payload: const u8[:]) {
    if kind == KIND_TUI_EEL {
        fuzz_tui_eel(payload);
    } else if kind == KIND_TUI_MILK {
        fuzz_tui_milk(payload);
    } else if kind == KIND_TUI_URI_MARQUEE {
        fuzz_tui_uri_marquee(payload);
    } else if kind == KIND_SOLOIST_WS {
        fuzz_soloist_ws(payload);
    } else if kind == KIND_DAEMON_HTTP {
        fuzz_daemon_http(payload);
    }
}

fn rt_run_batch(buf: const u8[:]) {
    var pos: i64 = 0;
    let cnt_u, ok_cnt = rt_read_u32(buf, pos);
    guard ok_cnt else { return; }
    let cnt_i: i64 = cnt_u;
    let count = min(cnt_i, MAX_BATCH_COUNT);
    for _ in count {
        guard pos < buf.len else { break; }
        let kind = buf[pos];
        pos += 1;
        let plen_u, ok_len = rt_read_u32(buf, pos);
        guard ok_len else { break; }
        let plen: i64 = plen_u;
        guard plen >= 0 && plen <= buf.len - pos else { break; }
        let payload = buf[pos..(pos + plen)];
        pos += plen;
        rt_dispatch_record(kind, payload);
    }
}

fn main() {
    guard arg_count() >= 2 else {
        print("usage: fuzz_runtime_target <batch.bin>\n");
        return;
    }
    var batch_path: u8[>..] = [];
    arg(1, batch_path);
    g_batch.clear();
    guard read_file(batch_path[..], g_batch) else {
        print("failed to read batch file\n");
        return;
    }
    rt_run_batch(g_batch[..]);
}
