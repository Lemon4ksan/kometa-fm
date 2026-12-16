// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: ctl cli tests ok
import std;
import os;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import smtc from "github.com/Lemon4ksan/goose-smtc@v0.1.0";
import kometa from "..";
import audio from "github.com/Lemon4ksan/goose-audio@v0.1.0";
import kometa_ipc from "../ipc";
import kometa_daemon from "../daemon";
import kometa_ctl from "../ctl";

fn parse_pair(a: const u8[:], b: const u8[:], out: kometa_ctl::CtlRequest&) -> bool {
    let args: const u8[:][2] = [a, b];
    return kometa_ctl::parse_ctl_args(args[..], out);
}

fn parse_one(a: const u8[:], out: kometa_ctl::CtlRequest&) -> bool {
    let args: const u8[:][1] = [a];
    return kometa_ctl::parse_ctl_args(args[..], out);
}

fn near_f64(a: f64, b: f64) -> bool {
    return abs(a - b) < 0.0001;
}

fn test_parse_valid() {
    var req = kometa_ctl::CtlRequest { .. };

    assert(parse_one("toggle", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.Toggle);
    assert(parse_one("play", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.Play);
    assert(parse_one("pause", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.Pause);
    assert(parse_one("next", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.Next);
    assert(parse_one("prev", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.Prev);
    assert(parse_one("quit", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.Quit);
    assert(parse_one("status", req) && req.action == kometa_ctl::CtlAction.Status);

    assert(parse_pair("seek", "-5", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SeekRelMs && req.cmd.arg_i64 == -5000);
    assert(parse_pair("seek", "+10", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SeekRelMs && req.cmd.arg_i64 == 10000);
    assert(parse_pair("seek", "30", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SeekAbsMs && req.cmd.arg_i64 == 30000);

    assert(parse_pair("vol", "+10", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SetVolumeRel && near_f64(req.cmd.arg_f64, 0.10));
    assert(parse_pair("vol", "-15", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SetVolumeRel && near_f64(req.cmd.arg_f64, -0.15));
    assert(parse_pair("vol", "80", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SetVolume && near_f64(req.cmd.arg_f64, 0.80));

    assert(parse_pair("rate", "1.25", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SetRate && near_f64(req.cmd.arg_f64, 1.25));
    assert(parse_pair("pitch", "on", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SetPitchPreserve && req.cmd.arg_bool);
    assert(parse_pair("pitch", "off", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SetPitchPreserve && !req.cmd.arg_bool);
    assert(parse_pair("crossfade", "1500", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SetCrossfade && req.cmd.arg_i64 == 1500 && req.cmd.arg_u8 == 255);

    assert(parse_pair("eq-preset", "Warm", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.EqLoadPreset);
    assert(kometa_ipc::ipc_text(req.cmd.text, req.cmd.text_len) == "Warm");

    assert(parse_one("eq-bypass", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.EqSetBypass && req.cmd.arg_u8 == 2);
    assert(parse_pair("eq-bypass", "on", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.EqSetBypass && req.cmd.arg_u8 == 0 && req.cmd.arg_bool);
    assert(parse_pair("eq-bypass", "off", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.EqSetBypass && req.cmd.arg_u8 == 0 && !req.cmd.arg_bool);

    assert(parse_pair("open", "C:\\music\\a.flac", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.QueueOpenUri);
    assert(kometa_ipc::ipc_text(req.cmd.text, req.cmd.text_len) == "C:\\music\\a.flac");
    assert(parse_pair("add", "https://example.com/live.aac", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.QueueAddUri);
    assert(kometa_ipc::ipc_text(req.cmd.text, req.cmd.text_len) == "https://example.com/live.aac");

    assert(parse_one("rec", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.RecordToggle && req.cmd.arg_i64 == 0);
    assert(parse_pair("rec", "on", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.RecordToggle && req.cmd.arg_i64 == 1);
    assert(parse_pair("rec", "off", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.RecordToggle && req.cmd.arg_i64 == 2);
    assert(parse_one("clip", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SaveClip && req.cmd.arg_i64 == 0);
    assert(parse_pair("clip", "20", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.SaveClip && req.cmd.arg_i64 == 20);
    assert(parse_pair("cue", "next.flac", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.DeckCueUri);
    assert(kometa_ipc::ipc_text(req.cmd.text, req.cmd.text_len) == "next.flac");
    assert(parse_pair("cue", "clear", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.DeckCueUri && req.cmd.text_len == 0);
    assert(parse_one("swap", req) && req.cmd.kind == kometa_ipc::DaemonCmdKind.DeckSwap);

    let flagged: const u8[:][6] = ["--port", "4712", "--dir", "C:\\tmp\\kfm", "vol", "50"];
    assert(kometa_ctl::parse_ctl_args(flagged[..], req));
    assert(req.port == 4712);
    assert(kometa_ipc::ipc_text(req.dir_override, req.dir_len) == "C:\\tmp\\kfm");
    assert(req.cmd.kind == kometa_ipc::DaemonCmdKind.SetVolume && near_f64(req.cmd.arg_f64, 0.50));
}

fn test_parse_errors() {
    var req = kometa_ctl::CtlRequest { .. };
    var empty: const u8[:][>..] = [];
    assert(!kometa_ctl::parse_ctl_args(empty[..], req));
    assert(!parse_one("bogus", req));
    assert(!parse_one("vol", req));
    assert(!parse_one("seek", req));
    assert(!parse_one("eq-preset", req));
    assert(!parse_pair("play", "extra", req));
    assert(!parse_pair("vol", "101", req));
    assert(!parse_pair("rate", "0.1", req));
    assert(!parse_pair("rate", "5.0", req));
    assert(!parse_pair("crossfade", "15000", req));
    assert(!parse_pair("pitch", "maybe", req));
    assert(!parse_pair("eq-bypass", "maybe", req));
    assert(!parse_pair("rec", "maybe", req));
    assert(!parse_pair("clip", "0", req));
    assert(!parse_pair("clip", "31", req));
    assert(!parse_one("cue", req));
    assert(!parse_pair("swap", "extra", req));
    let bad_port: const u8[:][3] = ["--port", "99999", "status"];
    assert(!kometa_ctl::parse_ctl_args(bad_port[..], req));
    var too_long: u8[260] = ['x'; 260];
    assert(!parse_pair("open", too_long[..], req));
}

fn pump_steps(eng: kometa_daemon::PlayerEngine&, meta: kometa_ipc::HubMetaMsg&, n: i64, last_sent: u64&) {
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    for _ in n {
        let _ = kometa_daemon::daemon_step_once(eng, meta, 16, last_sent, snap);
        sleep_ms(5);
    }
}

fn test_ctl_loopback_http() {
    let dir = str(".lit/cache/ctl_test_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], audio::AudioBackend.Null));
    defer eng.shutdown();

    var init_snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(init_snap);
    assert(qput(init_snap));

    let hargs = kometa_daemon::HubArgs { port: 0, .. };
    let tid = thread_spawn(kometa_daemon::hub_worker, hargs);
    var meta = qget<kometa_ipc::HubMetaMsg>();
    assert(meta.port > 0);
    assert(kometa_ipc::lockfile_write(dir[..], kometa_ipc::proc_pid(), meta.port));
    defer kometa_ipc::lockfile_remove(dir[..]);

    var port_str: u8[>..] = [];
    port_str.append(str(meta.port));

    // 1. Explicit --port: set volume to 72%
    var req = kometa_ctl::CtlRequest { .. };
    let c1: const u8[:][4] = ["--port", port_str[..], "vol", "72"];
    assert(kometa_ctl::parse_ctl_args(c1[..], req));
    var out: u8[>..] = [];
    assert(kometa_ctl::ctl_execute(req, out));

    // 2. Auto-discover via --dir lockfile: eq-preset Warm and rate 1.5
    let c2: const u8[:][4] = ["--dir", dir[..], "eq-preset", "Warm"];
    assert(kometa_ctl::parse_ctl_args(c2[..], req));
    assert(kometa_ctl::ctl_execute(req, out));

    let c3: const u8[:][4] = ["--dir", dir[..], "rate", "1.5"];
    assert(kometa_ctl::parse_ctl_args(c3[..], req));
    assert(kometa_ctl::ctl_execute(req, out));

    var last_sent: u64 = 0;
    pump_steps(eng, meta, 20, last_sent);

    // 3. Query status via --dir lockfile
    let c4: const u8[:][3] = ["--dir", dir[..], "status"];
    assert(kometa_ctl::parse_ctl_args(c4[..], req));
    out.clear();
    assert(kometa_ctl::ctl_execute(req, out));
    assert(find(out[..], "vol=72%") >= 0);
    assert(find(out[..], "rate=1.50x") >= 0);
    assert(find(out[..], "eq=Warm") >= 0);

    assert(qput(kometa_ipc::HubStopMsg { stop: true }));
    assert(thread_wait(tid));
}

fn main() {
    test_parse_valid();
    test_parse_errors();
    test_ctl_loopback_http();
    print("ctl cli tests ok\n");
}
