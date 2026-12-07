// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: daemon engine tests ok
import std;
import os;
import binary;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import kometa from "..";
import kometa_audio from "../audio";
import kometa_ipc from "../ipc";
import kometa_daemon from "../daemon";

fn write_test_wav_i16(path: const u8[:], sample_rate: u32, frames: i64, sample_val: i16) {
    var out: u8[>..] = [];
    let data_bytes = (frames * 4) as! u32;
    let riff_size = 36 + data_bytes;
    out.append("RIFF");
    binary::write_u32le(out, riff_size);
    out.append("WAVEfmt ");
    binary::write_u32le(out, 16);
    binary::write_u16le(out, 1);
    binary::write_u16le(out, 2);
    binary::write_u32le(out, sample_rate);
    binary::write_u32le(out, sample_rate * 4);
    binary::write_u16le(out, 4);
    binary::write_u16le(out, 16);
    out.append("data");
    binary::write_u32le(out, data_bytes);
    for _ in frames {
        binary::write_i16le(out, sample_val);
        binary::write_i16le(out, sample_val);
    }
    assert(write_file_atomic(path, out[..]));
}

fn pump_engine(eng: kometa_daemon::PlayerEngine&, steps: i64, dt_ms: i64 = 10) -> i64 {
    var total: i64 = 0;
    var changed = false;
    for _ in steps {
        total += eng.step_tick(dt_ms, changed);
    }
    return total;
}

fn test_local_mmap_playback_and_seek() {
    let dir = str(".lit/cache/daemon_eng_test_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir));

    let wav_a = str(dir, "/a.wav");
    write_test_wav_i16(wav_a[..], 48000, 48000, 12000);

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir, kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    var open_cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(open_cmd.text, open_cmd.text_len, wav_a[..]);
    assert(eng.apply_cmd(open_cmd));

    let played = pump_engine(eng, 20, 10);
    assert(played > 0);

    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.playing && !snap.paused && snap.sample_rate == 48000 && snap.duration_ms == 1000);

    let seek_cmd = kometa_ipc::DaemonCmd {
        kind:    kometa_ipc::DaemonCmdKind.SeekAbsMs,
        arg_i64: 500,
        ..
    };
    assert(eng.apply_cmd(seek_cmd));
    let _ = pump_engine(eng, 10, 10);
    eng.export_snapshot(snap);
    assert(snap.position_ms >= 500);
}

fn test_generator_eq_and_limiter() {
    let dir = str(".lit/cache/daemon_eng_gen_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir));
    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir, kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    assert(eng.apply_cmd(kometa_ipc::DaemonCmd {
        kind:     kometa_ipc::DaemonCmdKind.SetLimiter,
        arg_bool: true,
        ..
    }));
    assert(eng.apply_apo_text("Preamp: 6 dB\nFilter 1: ON PK Fc 1000 Hz Gain 18 dB Q 1.41\n", true));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd {
        kind:      kometa_ipc::DaemonCmdKind.GeneratorStart,
        arg_u8:    0,
        arg_f64:   1000.0,
        arg_f64_b: -3.0,
        ..
    }));

    let frames = pump_engine(eng, 15, 16);
    assert(frames > 0);
    var vis = kometa_ipc::DaemonVisPacket { .. };
    eng.export_vis(vis);
    assert(vis.playing && vis.l_peak_db > -60.0 && vis.l_peak_db <= 0.1);
}

fn test_dual_deck_equal_power_crossfade() {
    let dir = str(".lit/cache/daemon_eng_xf_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir));
    let wav_a = str(dir, "/xa.wav");
    let wav_b = str(dir, "/xb.wav");
    write_test_wav_i16(wav_a[..], 48000, 48000, 13000);
    write_test_wav_i16(wav_b[..], 48000, 48000, 13000);

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir, kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    assert(eng.apply_cmd(kometa_ipc::DaemonCmd {
        kind:    kometa_ipc::DaemonCmdKind.SetCrossfade,
        arg_i64: 400,
        arg_u8:  0,
        ..
    }));
    var open_a = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(open_a.text, open_a.text_len, wav_a[..]);
    assert(eng.apply_cmd(open_a));

    var add_b = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
    kometa_ipc::ipc_set_text16(add_b.text, add_b.text_len, wav_b[..]);
    assert(eng.apply_cmd(add_b));

    var saw_xfade = false;
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    for _ in 180 {
        let _ = pump_engine(eng, 1, 10);
        eng.export_snapshot(snap);
        if snap.crossfading { saw_xfade = true; }
        if snap.queue_idx == 1 && !snap.crossfading { break; }
    }
    assert(saw_xfade);
    assert(snap.queue_idx == 1);

    // Oversized crossfade (5000 ms > 1000 ms track) + manual Next must stay clean
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd {
        kind:    kometa_ipc::DaemonCmdKind.SetCrossfade,
        arg_i64: 5000,
        ..
    }));
    let _ = eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Prev, .. });
    let _ = pump_engine(eng, 4, 10);
    let _ = eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Next, .. });
    let _ = pump_engine(eng, 10, 10);
    eng.export_snapshot(snap);
    assert(snap.queue_idx == 1);
}

fn test_icy_head_normalization() {
    let raw = "ICY 200 OK\r\nicy-name:Kometa Radio\r\nicy-metaint: 16\r\n\r\nABCD";
    var hdr_end: i64 = 0;
    var metaint: i64 = 0;
    var is_icy = false;
    var status:  i32     = 0;
    var loc:     u8[256] = [0; 256];
    var loc_len: u16     = 0;
    let done, ok = kometa_daemon::ingest_parse_http_head(
        raw, hdr_end, metaint, is_icy, status, loc, loc_len,
    );
    assert(done && ok && is_icy && status == 200 && metaint == 16);
    assert(raw[hdr_end..] == "ABCD");
}

fn main() {
    test_icy_head_normalization();
    test_local_mmap_playback_and_seek();
    test_generator_eq_and_limiter();
    test_dual_deck_equal_power_crossfade();
    print("daemon engine tests ok\n");
}
