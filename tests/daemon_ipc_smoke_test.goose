// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: daemon ipc smoke ok
import std;
import os;
import binary;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import audio from "github.com/Lemon4ksan/goose-audio@v0.1.0";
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

    var sink = audio::AudioSink { .. };
    let opened = sink.open(audio::AudioOutputConfig {
        sample_rate:   48000,
        channels:      2,
        buffer_frames: 2048,
        backend:       audio::AudioBackend.Null,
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

fn encode_legacy_vis1(pkt: const kometa_ipc::DaemonVisPacket&, out: u8[>..]&) {
    out.clear();
    out.append(kometa_ipc::VIS1_MAGIC);
    binary::write_u8(out, kometa_ipc::VIS1_VERSION);
    let flags: u8 = (if pkt.playing { 1 } else { 0 })
        | (if pkt.paused { 2 } else { 0 })
        | (if pkt.crossfading { 4 } else { 0 })
        | (if pkt.clip_l { 8 } else { 0 })
        | (if pkt.clip_r { 16 } else { 0 })
        | (if pkt.lim_active { 32 } else { 0 });
    binary::write_u8(out, flags);
    let n_b = clamp(pkt.band_count as i64, 0, kometa_ipc::VIS_BAND_CAP);
    let n_s = clamp(pkt.scope_len as i64, 0, kometa_ipc::VIS_SCOPE_CAP);
    let n_g = clamp(pkt.gonio_len as i64, 0, kometa_ipc::VIS_GONIO_CAP);
    binary::write_u8(out, n_b as! u8);
    binary::write_u8(out, n_s as! u8);
    binary::write_u8(out, n_g as! u8);
    binary::write_u64le(out, pkt.seq);
    binary::write_u64le(out, pkt.position_ms);
    binary::write_u64le(out, pkt.duration_ms);
    binary::write_f32le(out, pkt.crossfade_a);
    binary::write_f32le(out, pkt.l_peak_db);
    binary::write_f32le(out, pkt.r_peak_db);
    binary::write_f32le(out, pkt.l_rms_db);
    binary::write_f32le(out, pkt.r_rms_db);
    binary::write_f32le(out, pkt.l_hold_db);
    binary::write_f32le(out, pkt.r_hold_db);
    binary::write_f32le(out, pkt.lufs_s_db);
    binary::write_f32le(out, pkt.correlation);
    binary::write_f32le(out, pkt.balance);
    for i in n_b { binary::write_u8(out, pkt.levels_q[i]); }
    for i in n_b { binary::write_u8(out, pkt.peaks_q[i]); }
    for i in n_s { binary::write_i8(out, pkt.scope_q[i]); }
    for i in n_g { binary::write_i8(out, pkt.gonio_x[i]); }
    for i in n_g { binary::write_i8(out, pkt.gonio_y[i]); }
}

fn test_vis2_roundtrip_vis1_compat_and_guards() {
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
        bass_energy: 201,
        mid_energy:  144,
        high_energy: 89,
        beat_pulse:  177,
        pcm_len:     256,
        ..
    };
    for i in 64 {
        pkt.levels_q[i] = ((i * 3) % 256) as! u8;
        pkt.peaks_q[i] = ((i * 3 + 10) % 256) as! u8;
        pkt.scope_q[i] = ((i % 25) * 4 - 48) as! i8;
        pkt.levels_l_q[i] = ((i * 5 + 1) % 256) as! u8;
        pkt.levels_r_q[i] = ((i * 5 + 7) % 256) as! u8;
        pkt.levels_mid_q[i] = ((i * 7 + 3) % 256) as! u8;
        pkt.levels_side_q[i] = ((i * 2 + 9) % 256) as! u8;
        pkt.scope_r_q[i] = (48 - (i % 25) * 4) as! i8;
    }
    for i in 32 {
        pkt.gonio_x[i] = (i * 3 - 40) as! i8;
        pkt.gonio_y[i] = (40 - i * 2) as! i8;
    }
    for i in 256 {
        pkt.pcm_l_q[i] = ((i * 197) - 20000) as! i16;
        pkt.pcm_r_q[i] = (20000 - (i * 173)) as! i16;
    }

    var raw: u8[>..] = [];
    assert(kometa_ipc::vis_encode(pkt, raw));
    assert(raw.len >= 5 && raw[..4] == kometa_ipc::VIS2_MAGIC && raw[4] == kometa_ipc::VIS2_VERSION);
    var out = kometa_ipc::DaemonVisPacket { .. };
    assert(kometa_ipc::vis_decode(raw[..], out));
    assert(out.seq == 17 && out.playing && !out.paused && out.crossfading);
    assert(out.clip_r && !out.clip_l && out.lim_active && out.position_ms == 12345 && out.duration_ms == 65432);
    assert(out.levels_q[10] == pkt.levels_q[10] && out.peaks_q[10] == pkt.peaks_q[10]);
    assert(out.scope_q[15] == pkt.scope_q[15] && out.gonio_y[7] == pkt.gonio_y[7]);
    assert(out.bass_energy == 201 && out.mid_energy == 144 && out.high_energy == 89 && out.beat_pulse == 177);
    assert(out.pcm_len == 256);
    assert(out.levels_l_q[19] == pkt.levels_l_q[19] && out.levels_r_q[19] == pkt.levels_r_q[19]);
    assert(out.levels_mid_q[23] == pkt.levels_mid_q[23] && out.levels_side_q[23] == pkt.levels_side_q[23]);
    assert(out.scope_r_q[15] == pkt.scope_r_q[15]);
    assert(out.pcm_l_q[0] == pkt.pcm_l_q[0] && out.pcm_l_q[255] == pkt.pcm_l_q[255]);
    assert(out.pcm_r_q[0] == pkt.pcm_r_q[0] && out.pcm_r_q[255] == pkt.pcm_r_q[255]);

    // Legacy VIS1 must decode cleanly and zero VIS2-only fields even if `out` had prior data
    var raw_v1: u8[>..] = [];
    encode_legacy_vis1(pkt, raw_v1);
    assert(kometa_ipc::vis_decode(raw_v1[..], out));
    assert(out.seq == 17 && out.levels_q[10] == pkt.levels_q[10] && out.scope_q[15] == pkt.scope_q[15]);
    assert(out.bass_energy == 0 && out.mid_energy == 0 && out.high_energy == 0 && out.beat_pulse == 0);
    assert(out.pcm_len == 0 && out.levels_l_q[19] == 0 && out.levels_side_q[23] == 0);
    assert(out.scope_r_q[15] == 0 && out.pcm_l_q[0] == 0 && out.pcm_r_q[255] == 0);

    // Truncated, trailing garbage, or bad magic must fail
    assert(!kometa_ipc::vis_decode(raw[..raw.len - 1], out));
    assert(!kometa_ipc::vis_decode(raw_v1[..raw_v1.len - 1], out));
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

    snap.queue_rev = 12;
    snap.playlist_rev = 4;
    kometa_ipc::ipc_set_text8(snap.active_playlist, snap.active_playlist_len, "Evening Mix");
    snap.bitrate_kbps = 320;
    snap.bit_depth = 24;

    var snap_json: u8[>..] = [];
    assert(kometa_ipc::snapshot_to_json(snap, snap_json));
    var snap_out = kometa_ipc::DaemonStateSnapshot { .. };
    assert(kometa_ipc::snapshot_from_json(snap_json[..], snap_out));
    assert(snap_out.state_ver == 9 && snap_out.playing && snap_out.pitch_preserve);
    assert(snap_out.crossfade_ms == 2500 && snap_out.eq_band_count == 1 && snap_out.queue_count == 1);
    assert(kometa_ipc::ipc_text(snap_out.title, snap_out.title_len) == "Test \"Live\"");
    assert(kometa_ipc::ipc_text(snap_out.queue_items[0].title, snap_out.queue_items[0].title_len) == "Song A");
    assert(snap_out.queue_rev == 12 && snap_out.playlist_rev == 4);
    assert(kometa_ipc::ipc_text(snap_out.active_playlist, snap_out.active_playlist_len) == "Evening Mix");
    assert(snap_out.bitrate_kbps == 320 && snap_out.bit_depth == 24);

    // Backwards-compatible decode when new optional fields are omitted
    let legacy_json = "{\"ver\":3,\"playing\":true,\"vol\":0.5}";
    assert(kometa_ipc::snapshot_from_json(legacy_json, snap_out));
    assert(snap_out.state_ver == 3 && snap_out.playing && snap_out.queue_rev == 0 && snap_out.playlist_rev == 0);
    assert(snap_out.active_playlist_len == 0 && snap_out.bitrate_kbps == 0 && snap_out.bit_depth == 0);
}

fn test_queue_and_playlists_wire_roundtrip() {
    // Playlist commands roundtrip
    let pl_kinds: kometa_ipc::DaemonCmdKind[4] = [
        kometa_ipc::DaemonCmdKind.PlaylistLoad,
        kometa_ipc::DaemonCmdKind.PlaylistSave,
        kometa_ipc::DaemonCmdKind.PlaylistNew,
        kometa_ipc::DaemonCmdKind.PlaylistDelete,
    ];
    for &pk in pl_kinds {
        var c = kometa_ipc::DaemonCmd { kind: pk, arg_bool: true, .. };
        kometa_ipc::ipc_set_text16(c.text, c.text_len, "Night \"Jazz\" \\ Mix");
        var js: u8[>..] = [];
        assert(kometa_ipc::cmd_to_json(c, js));
        var cout = kometa_ipc::DaemonCmd { .. };
        assert(kometa_ipc::cmd_from_json(js[..], cout));
        assert(cout.kind == pk && cout.arg_bool);
        assert(kometa_ipc::ipc_text(cout.text, cout.text_len) == "Night \"Jazz\" \\ Mix");
    }

    // Full queue JSON roundtrip with >20 items and exact escaping
    var refs:     kometa_ipc::QueueItemRef[30] = [kometa_ipc::QueueItemRef { .. }; 30];
    var uri_bufs: u8[64][30]                   = [[0; 64]; 30];
    var lbl_bufs: u8[64][30]                   = [[0; 64]; 30];
    var uri_lens: u8[30]                       = [0; 30];
    var lbl_lens: u8[30]                       = [0; 30];
    for i in 30 {
        let u = str("C:\\music\\track_", i, ".flac");
        let l = if i == 0 { str("Track \"0\" \\ Привет") } else { str("Track #", i) };
        kometa_ipc::ipc_set_text8(uri_bufs[i][..], uri_lens[i], u[..]);
        kometa_ipc::ipc_set_text8(lbl_bufs[i][..], lbl_lens[i], l[..]);
        refs[i] = kometa_ipc::QueueItemRef {
            uri:         uri_bufs[i][..uri_lens[i]],
            label:       lbl_bufs[i][..lbl_lens[i]],
            duration_ms: (1000 + i * 500) as! u64,
            is_stream:   (i == 29),
        };
    }

    var qt = kometa_ipc::DaemonQueueText { .. };
    assert(kometa_ipc::ipc_encode_queue_text(42, 7, 30, refs[..], qt));
    assert(qt.rev == 42 && qt.len > 0);

    var dec_items: kometa_ipc::QueueJsonItem[32] = [kometa_ipc::QueueJsonItem { .. }; 32];
    var dec_rev:   u64                           = 0;
    var dec_cur:   i64                           = -1;
    var dec_tot:   i64                           = 0;
    var dec_cnt:   i64                           = 0;
    assert(kometa_ipc::queue_json_decode(
        kometa_ipc::ipc_text(qt.data, qt.len),
        dec_rev, dec_cur, dec_tot, dec_items[..], dec_cnt,
    ));
    assert(dec_rev == 42 && dec_cur == 7 && dec_tot == 30 && dec_cnt == 30);
    assert(kometa_ipc::ipc_text(dec_items[0].uri, dec_items[0].uri_len) == "C:\\music\\track_0.flac");
    assert(kometa_ipc::ipc_text(dec_items[0].label, dec_items[0].label_len) == "Track \"0\" \\ Привет");
    assert(dec_items[29].is_stream && dec_items[29].duration_ms == 15500);

    // Overflow protection: >49152 bytes truncates trailing items safely while preserving valid JSON
    var big_refs: kometa_ipc::QueueItemRef[128] = [kometa_ipc::QueueItemRef { .. }; 128];
    var big_uri:  u8[256]                       = ['a'; 256];
    var big_lbl:  u8[128]                       = ['b'; 128];
    for i in 128 {
        big_refs[i] = kometa_ipc::QueueItemRef {
            uri:         big_uri[..],
            label:       big_lbl[..],
            duration_ms: 12345,
            is_stream:   false,
        };
    }
    var big_qt = kometa_ipc::DaemonQueueText { .. };
    assert(kometa_ipc::ipc_encode_queue_text(99, 0, 128, big_refs[..], big_qt));
    assert(big_qt.len > 0 && big_qt.len <= kometa_ipc::QUEUE_TEXT_CAP);
    var big_out: kometa_ipc::QueueJsonItem[128] = [kometa_ipc::QueueJsonItem { .. }; 128];
    assert(kometa_ipc::queue_json_decode(
        kometa_ipc::ipc_text(big_qt.data, big_qt.len),
        dec_rev, dec_cur, dec_tot, big_out[..], dec_cnt,
    ));
    assert(dec_rev == 99 && dec_tot == 128 && dec_cnt > 0 && dec_cnt < 128);

    // DaemonPlaylistList JSON roundtrip + escaping
    var pl = kometa_ipc::DaemonPlaylistList { rev: 5, count: 2, .. };
    kometa_ipc::ipc_set_text8(pl.active, pl.active_len, "Mix \"A\"");
    kometa_ipc::ipc_set_text8(pl.names[0][..], pl.lens[0], "Mix \"A\"");
    kometa_ipc::ipc_set_text8(pl.names[1][..], pl.lens[1], "Chill");
    var pl_js: u8[>..] = [];
    kometa_ipc::playlists_to_json(pl, pl_js);
    var pl2 = kometa_ipc::DaemonPlaylistList { .. };
    assert(kometa_ipc::playlists_from_json(pl_js[..], pl2));
    assert(pl2.rev == 5 && pl2.count == 2);
    assert(kometa_ipc::ipc_text(pl2.active, pl2.active_len) == "Mix \"A\"");
    assert(kometa_ipc::ipc_text(pl2.names[0][..], pl2.lens[0]) == "Mix \"A\"");
    assert(kometa_ipc::ipc_text(pl2.names[1][..], pl2.lens[1]) == "Chill");
}

fn test_lockfile_and_proc_pid() {
    let pid = kometa_ipc::proc_pid();
    assert(pid > 0);
    assert(kometa_ipc::proc_is_alive(pid));
    assert(!kometa_ipc::proc_is_alive(0));

    var cwd: u8[>..] = [];
    assert(kometa_ipc::proc_cwd(cwd) && cwd.len > 0);
    assert(kometa_ipc::proc_arg_count() >= 1);
    var arg0: u8[>..] = [];
    kometa_ipc::proc_arg(0, arg0);
    assert(arg0.len > 0);

    var tmp_dir: u8[>..] = [];
    assert(kometa_ipc::resolve_data_dir("", tmp_dir));
    assert(tmp_dir.len > 0);

    let test_dir = str(".lit/cache/ipc_lock_test_", pid);
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(make_dir(test_dir));
    assert(kometa_ipc::lockfile_write(test_dir, pid, 47123));

    var out_pid:  i64 = 0;
    var out_port: u16 = 0;
    assert(kometa_ipc::lockfile_read(test_dir, out_pid, out_port));
    assert(out_pid == (pid as! i64) && out_port == 47123);
    kometa_ipc::lockfile_remove(test_dir);
    assert(!kometa_ipc::lockfile_read(test_dir, out_pid, out_port));
}

fn main() {
    test_thread_wing_and_audio_smoke();
    test_vis2_roundtrip_vis1_compat_and_guards();
    test_json_cmd_and_snapshot_roundtrip();
    test_queue_and_playlists_wire_roundtrip();
    test_lockfile_and_proc_pid();
    print("daemon ipc smoke ok\n");
}
