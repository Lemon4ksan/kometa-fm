// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: daemon ipc smoke ok
import std;
import os;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import kometa from "..";
import kometa_audio from "../audio";
import kometa_ipc from "../ipc";

namespace net = wing_net;
namespace rt = wing_realtime;

struct SmokeHubPort {
    port: u16 = 0,
}

thread_fn smoke_hub_worker(seed: i64) {
    let ok_init = net::tcp_init();
    assert(ok_init);
    let lfd = net::tcp_listen("127.0.0.1", 0, 8);
    assert(lfd > 0);
    let port = net::tcp_getsockname_port(lfd);
    assert(port > 0);

    var tree = rt::TopicTree { .. };
    let _ = tree.subscribe(999, "state");
    let _ = tree.unsubscribe_all(999);

    let _ = qput(SmokeHubPort { port: port });
    let cmd = qget<kometa_ipc::DaemonCmd>();
    assert(cmd.kind == kometa_ipc::DaemonCmdKind.Quit && cmd.arg_i64 == seed);
    net::tcp_close(lfd);
}

fn test_thread_wing_and_audio_smoke() {
    let tid = thread_spawn(smoke_hub_worker, 42);
    let p = qget<SmokeHubPort>();
    assert(p.port > 0);

    var sink = kometa_audio::AudioSink { .. };
    let opened = sink.open(kometa_audio::AudioOutputConfig {
        sample_rate:   48000,
        channels:      2,
        buffer_frames: 2048,
        backend:       kometa_audio::AudioBackend.Null,
    });
    assert(opened);
    sink.close();

    var qcmd = kometa_ipc::DaemonCmd {
        kind:    kometa_ipc::DaemonCmdKind.Quit,
        arg_i64: 42,
        ..
    };
    assert(qput(qcmd));
    assert(thread_wait(tid));
}

fn test_vis1_roundtrip_and_guards() {
    var pkt = kometa_ipc::DaemonVisPacket {
        seq:         17,
        playing:     true,
        paused:      false,
        crossfading: true,
        crossfade_a: 0.35,
        l_peak_db:   -3.25,
        r_peak_db:   -4.5,
        l_rms_db:    -11.0,
        r_rms_db:    -12.5,
        l_hold_db:   -1.5,
        r_hold_db:   -2.0,
        lufs_s_db:   -14.2,
        correlation: 0.88,
        balance:     -0.05,
        clip_l:      false,
        clip_r:      true,
        lim_active:  true,
        position_ms: 12345,
        duration_ms: 65432,
        band_count:  64,
        scope_len:   64,
        gonio_len:   32,
        ..
    };
    for i in 64 {
        pkt.levels_q[i] = ((i * 3) % 256) as! u8;
        pkt.peaks_q[i] = ((i * 3 + 10) % 256) as! u8;
        pkt.scope_q[i] = ((i % 25) * 4 - 48) as! i8;
    }
    for i in 32 {
        pkt.gonio_x[i] = (i * 3 - 40) as! i8;
        pkt.gonio_y[i] = (40 - i * 2) as! i8;
    }

    var raw: u8[>..] = [];
    assert(kometa_ipc::vis_encode(pkt, raw));
    var out = kometa_ipc::DaemonVisPacket { .. };
    assert(kometa_ipc::vis_decode(raw[..], out));
    assert(out.seq == 17 && out.playing && !out.paused && out.crossfading);
    assert(out.clip_r && !out.clip_l && out.lim_active && out.position_ms == 12345 && out.duration_ms == 65432);
    assert(out.levels_q[10] == pkt.levels_q[10] && out.peaks_q[10] == pkt.peaks_q[10]);
    assert(out.scope_q[15] == pkt.scope_q[15] && out.gonio_y[7] == pkt.gonio_y[7]);

    // Truncated or bad magic must fail
    assert(!kometa_ipc::vis_decode(raw[..raw.len - 1], out));
    raw[0] = 'X';
    assert(!kometa_ipc::vis_decode(raw[..], out));
}

fn test_json_cmd_and_snapshot_roundtrip() {
    var cmd = kometa_ipc::DaemonCmd {
        kind: kometa_ipc::DaemonCmdKind.QueueOpenUri,
        ..
    };
    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, "C:\\music\\Track \"1\".flac");
    var cmd_json: u8[>..] = [];
    assert(kometa_ipc::cmd_to_json(cmd, cmd_json));
    var cmd_out = kometa_ipc::DaemonCmd { .. };
    assert(kometa_ipc::cmd_from_json(cmd_json[..], cmd_out));
    assert(cmd_out.kind == kometa_ipc::DaemonCmdKind.QueueOpenUri);
    assert(kometa_ipc::ipc_text(cmd_out.text, cmd_out.text_len) == "C:\\music\\Track \"1\".flac");

    var snap = kometa_ipc::DaemonStateSnapshot {
        state_ver:        9,
        playing:          true,
        volume:           0.85,
        playback_rate:    1.15,
        pitch_preserve:   true,
        crossfade_ms:     2500,
        eq_band_count:    1,
        queue_count:      1,
        queue_idx:        0,
        queue_window_len: 1,
        ..
    };
    snap.eq_bands[0] = kometa_ipc::EqBandDto {
        enabled: true,
        channel: 0,
        kind:    5,
        freq_hz: 1000.0,
        q:       1.4,
        gain_db: 4.5,
    };
    kometa_ipc::ipc_set_text8(snap.title, snap.title_len, "Test \"Live\"");
    kometa_ipc::ipc_set_text8(snap.queue_items[0].title, snap.queue_items[0].title_len, "Song A");

    var snap_json: u8[>..] = [];
    assert(kometa_ipc::snapshot_to_json(snap, snap_json));
    var snap_out = kometa_ipc::DaemonStateSnapshot { .. };
    assert(kometa_ipc::snapshot_from_json(snap_json[..], snap_out));
    assert(snap_out.state_ver == 9 && snap_out.playing && snap_out.pitch_preserve);
    assert(snap_out.crossfade_ms == 2500 && snap_out.eq_band_count == 1 && snap_out.queue_count == 1);
    assert(kometa_ipc::ipc_text(snap_out.title, snap_out.title_len) == "Test \"Live\"");
    assert(kometa_ipc::ipc_text(snap_out.queue_items[0].title, snap_out.queue_items[0].title_len) == "Song A");
}

fn test_lockfile_and_proc_pid() {
    let pid = kometa_ipc::proc_pid();
    assert(pid > 0);
    assert(kometa_ipc::proc_is_alive(pid));
    assert(!kometa_ipc::proc_is_alive(0));

    var tmp_dir: u8[>..] = [];
    assert(kometa_ipc::resolve_data_dir("", tmp_dir));
    assert(tmp_dir.len > 0);

    let test_dir = str(".lit/cache/ipc_lock_test_", pid);
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(make_dir(test_dir));
    assert(kometa_ipc::lockfile_write(test_dir, pid, 47123));

    var out_pid:  u64 = 0;
    var out_port: u16 = 0;
    assert(kometa_ipc::lockfile_read(test_dir, out_pid, out_port));
    assert(out_pid == pid && out_port == 47123);
    kometa_ipc::lockfile_remove(test_dir);
    assert(!kometa_ipc::lockfile_read(test_dir, out_pid, out_port));
}

fn main() {
    test_thread_wing_and_audio_smoke();
    test_vis1_roundtrip_and_guards();
    test_json_cmd_and_snapshot_roundtrip();
    test_lockfile_and_proc_pid();
    print("daemon ipc smoke ok\n");
}
