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
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import smtc from "github.com/Lemon4ksan/goose-smtc@v0.1.0";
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
    assert(!vis.clip_l && !vis.clip_r && vis.lim_active);
    assert(vis.pcm_len > 0 && vis.pcm_len <= kometa_ipc::VIS_PCM_CAP as! u16);
    assert(vis.mid_energy > 100);

    // With limiter disabled, the same +24 dB boost clips and clears lim_active.
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd {
        kind:     kometa_ipc::DaemonCmdKind.SetLimiter,
        arg_bool: false,
        ..
    }));
    let _ = eng.sink.drain_pending(0);
    let _ = pump_engine(eng, 4, 16);
    eng.export_vis(vis);
    assert(vis.clip_l && vis.clip_r && !vis.lim_active);
    assert(vis.l_hold_db >= -0.05 && vis.r_hold_db >= -0.05);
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
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Next, .. }));
    assert(!eng.crossfading);
    let _ = pump_engine(eng, 10, 10);
    eng.export_snapshot(snap);
    assert(snap.queue_idx == 1 && !snap.crossfading && snap.playing && !snap.paused);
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

fn test_phase3_regressions() {
    let dir = str(".lit/cache/daemon_reg_test_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    // Crossfade curve must survive SetCrossfade with sentinel u8=255
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfadeCurve, arg_u8: 1, .. }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd {
        kind:    kometa_ipc::DaemonCmdKind.SetCrossfade,
        arg_i64: 1500,
        arg_u8:  255,
        ..
    }));
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.crossfade_ms == 1500 && snap.crossfade_curve == 1);

    // EqSavePreset -> EqDeletePreset deletes preset and clears active_preset
    var save_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSavePreset, .. };
    kometa_ipc::ipc_set_text16(save_c.text, save_c.text_len, "TempCustom");
    assert(eng.apply_cmd(save_c));
    eng.export_snapshot(snap);
    assert(kometa_ipc::ipc_text(snap.eq_preset, snap.eq_preset_len) == "TempCustom");

    var del_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqDeletePreset, .. };
    kometa_ipc::ipc_set_text16(del_c.text, del_c.text_len, "TempCustom");
    assert(eng.apply_cmd(del_c));
    eng.export_snapshot(snap);
    assert(snap.eq_preset_len == 0);
    assert(!eng.apply_cmd(del_c));

    // QueueRemoveAt uses order index and updates queue state
    var add0 = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
    kometa_ipc::ipc_set_text16(add0.text, add0.text_len, "track0.wav");
    assert(eng.apply_cmd(add0));
    var add1 = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
    kometa_ipc::ipc_set_text16(add1.text, add1.text_len, "track1.wav");
    assert(eng.apply_cmd(add1));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueRemoveAt, arg_i64: 0, .. }));
    eng.export_snapshot(snap);
    assert(snap.queue_count == 1 && snap.queue_window_len == 1);
    assert(kometa_ipc::ipc_text(snap.queue_items[0].uri, snap.queue_items[0].uri_len) == "track1.wav");

    // HLS URL classification and relative segment resolution
    var h:  u8[..128] = [];
    var p:  u16       = 0;
    var pa: u8[..256] = [];
    assert(kometa_daemon::ingest_split_url("https://radio.test/live/master.m3u8?tok=1", h, p, pa) == kometa_daemon::IngestScheme.HlsPlaylist);
    var resolved: u8[>..] = [];
    assert(kometa_daemon::ingest_resolve_url("https://radio.test/live/master.m3u8?tok=1", "sub/seg0.aac", resolved));
    assert(resolved[..] == "https://radio.test/live/sub/seg0.aac");
    assert(kometa_daemon::ingest_resolve_url("https://radio.test/live/master.m3u8", "/init.mp4", resolved));
    assert(resolved[..] == "https://radio.test/init.mp4");
}

fn test_step1_reconnect_ssrf_and_trim() {
    assert(kometa_daemon::ingest_is_local_host("127.0.0.1"));
    assert(kometa_daemon::ingest_is_local_host("[::1]"));
    assert(kometa_daemon::ingest_is_local_host("172.16.0.5"));
    assert(kometa_daemon::ingest_is_local_host("172.31.255.1"));
    assert(!kometa_daemon::ingest_is_local_host("172.32.0.1"));
    assert(kometa_daemon::ingest_is_local_host("100.64.1.2"));
    assert(!kometa_daemon::ingest_is_local_host("100.128.0.1"));
    assert(kometa_daemon::ingest_is_local_host("169.254.10.20"));
    assert(kometa_daemon::ingest_is_local_host("fe80::1"));
    assert(!kometa_daemon::ingest_is_local_host("8.8.8.8"));

    var s = kometa_ipc::DaemonStateSnapshot { reconnecting: true, .. };
    kometa_ipc::ipc_set_text8(s.last_error, s.last_error_len, "Stream dropped (retry 1/5)");
    var js: u8[>..] = [];
    assert(kometa_ipc::snapshot_to_json(s, js));
    var s2 = kometa_ipc::DaemonStateSnapshot { .. };
    assert(kometa_ipc::snapshot_from_json(js[..], s2));
    assert(s2.reconnecting && kometa_ipc::ipc_text(s2.last_error, s2.last_error_len) == "Stream dropped (retry 1/5)");

    // Stream reconnect scheduling recovers until retry budget exhausts
    var f = kometa_daemon::DeckFeeder { kind: kometa_daemon::FeederKind.TcpIcy, .. };
    kometa_ipc::ipc_set_text16(f.uri, f.uri_len, "http://radio.invalid/live.mp3");
    assert(kometa_daemon::feeder_schedule_retry(f, "Disconnect"));
    assert(f.reconnecting && f.reconnect_attempts == 1 && f.next_retry_ns > 0);
    f.reconnect_attempts = kometa_daemon::INGEST_MAX_RECONNECTS;
    assert(!kometa_daemon::feeder_schedule_retry(f, "Disconnect"));
    assert(!f.reconnecting);

    // Silence trim advances base_pos_ms across silent leading chunk so timer does not lag
    let dir = str(".lit/cache/daemon_trim_test_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    let wav_s = str(dir[..], "/sil.wav");
    write_test_wav_i16(wav_s[..], 48000, 96000, 0);
    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetSilenceTrim, arg_bool: true, .. }));
    var oc = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(oc.text, oc.text_len, wav_s[..]);
    assert(eng.apply_cmd(oc));
    let _ = pump_engine(eng, 4, 10);
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.position_ms > 0);
}

fn test_step2_probe_resume_and_gapless() {
    let dir = str(".lit/cache/daemon_step2_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    let wav_a = str(dir[..], "/probe_track.wav");
    let wav_b = str(dir[..], "/gapless_next.wav");
    write_test_wav_i16(wav_a[..], 48000, 96000, 3000);
    write_test_wav_i16(wav_b[..], 48000, 24000, 4000);

    // 1. QueueAddUri auto-probes local WAV duration_ms and basename title without playing
    var eng1 = kometa_daemon::PlayerEngine { .. };
    assert(eng1.init(dir[..], kometa_audio::AudioBackend.Null));
    var add_a = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
    kometa_ipc::ipc_set_text16(add_a.text, add_a.text_len, wav_a[..]);
    assert(eng1.apply_cmd(add_a));

    var snap1 = kometa_ipc::DaemonStateSnapshot { .. };
    eng1.export_snapshot(snap1);
    assert(snap1.queue_count == 1);
    assert(snap1.queue_window_len == 1);
    assert(snap1.queue_items[0].duration_ms == 2000);
    assert(kometa_ipc::ipc_text(snap1.queue_items[0].title, snap1.queue_items[0].title_len) == "probe_track.wav");

    // Open track, seek to 900ms, pause, shutdown cleanly to flush resume position
    assert(eng1.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Play, .. }));
    assert(eng1.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SeekAbsMs, arg_i64: 900, .. }));
    assert(eng1.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Pause, .. }));
    eng1.shutdown();

    // 2. Startup resumes saved track paused at saved position
    var eng2 = kometa_daemon::PlayerEngine { .. };
    assert(eng2.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng2.shutdown();
    var snap2 = kometa_ipc::DaemonStateSnapshot { .. };
    eng2.export_snapshot(snap2);
    assert(snap2.playing && snap2.paused);
    assert(snap2.queue_idx == 0);
    assert(snap2.duration_ms == 2000);
    assert(snap2.position_ms >= 850 && snap2.position_ms <= 950);

    // 3. Gapless handoff (crossfade_ms == 0) pre-opens Deck B and swaps to active_deck == 1 cleanly
    let gdir = str(".lit/cache/daemon_gapless_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(gdir[..]));
    let wav_g1 = str(gdir[..], "/g1.wav");
    write_test_wav_i16(wav_g1[..], 48000, 24000, 2500);
    var eng3 = kometa_daemon::PlayerEngine { .. };
    assert(eng3.init(gdir[..], kometa_audio::AudioBackend.Null));
    defer eng3.shutdown();
    assert(eng3.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfade, arg_i64: 0, arg_u8: 2, .. }));
    var oc = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(oc.text, oc.text_len, wav_g1[..]);
    assert(eng3.apply_cmd(oc));
    var ac = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
    kometa_ipc::ipc_set_text16(ac.text, ac.text_len, wav_b[..]);
    assert(eng3.apply_cmd(ac));

    var saw_preopen = false;
    var swapped_gapless = false;
    var chg = false;
    for _ in 120 {
        let _ = kometa_daemon::step_tick(eng3, 20, chg);
        let _ = eng3.sink.drain_pending(0);
        if eng3.next_preopened && !eng3.crossfading && eng3.deck_b.active && eng3.active_deck == 0 {
            saw_preopen = true;
        }
        if eng3.active_deck == 1 && !eng3.crossfading {
            swapped_gapless = true;
            break;
        }
    }
    assert(saw_preopen);
    assert(swapped_gapless);
    var snap3 = kometa_ipc::DaemonStateSnapshot { .. };
    eng3.export_snapshot(snap3);
    assert(snap3.queue_idx == 1);
    assert(snap3.playing);
}

fn verify_wav_file(path: const u8[:]) {
    assert(path.len > 0 && file_exists(path));
    var payload: u8[>..] = [];
    assert(read_file(path, payload));
    assert(payload.len >= 44);
    assert(payload[0] == 'R' && payload[1] == 'I' && payload[2] == 'F' && payload[3] == 'F');
    assert(payload[8] == 'W' && payload[9] == 'A' && payload[10] == 'V' && payload[11] == 'E');
    var r = binary::reader(payload[40..44]);
    let data_u32, ok_sz = binary::read_u32le(r);
    assert(ok_sz);
    let data_sz = data_u32 as i64;
    assert(data_sz > 0 && payload.len == 44 + data_sz);
}

fn test_step3_dvr_clip_rec_and_cue_swap() {
    let dir = str(".lit/cache/daemon_step3_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    let wav_a = str(dir[..], "/deck_a.wav");
    let wav_b = str(dir[..], "/cue_b.wav");
    write_test_wav_i16(wav_a[..], 48000, 96000, 3500);
    write_test_wav_i16(wav_b[..], 48000, 96000, 5500);

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfade, arg_i64: 200, arg_u8: 0, .. }));

    var oc = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(oc.text, oc.text_len, wav_a[..]);
    assert(eng.apply_cmd(oc));
    let _ = pump_engine(eng, 60, 20);

    // 1. SaveClip writes valid 1s WAV from DVR ring
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.dvr_secs >= 1);
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SaveClip, arg_i64: 1, .. }));
    eng.export_snapshot(snap);
    assert(snap.clip_count == 1);
    let clip_path = kometa_daemon::dvr_buf_text(eng.dvr.last_clip, eng.dvr.last_clip_len);
    verify_wav_file(clip_path);

    // 2. RecordToggle streams live WAV and finalizes valid RIFF header on stop
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, arg_i64: 1, .. }));
    let _ = pump_engine(eng, 20, 20);
    eng.export_snapshot(snap);
    assert(snap.recording && snap.rec_ms > 0);
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, arg_i64: 2, .. }));
    eng.export_snapshot(snap);
    assert(!snap.recording && snap.clip_count == 2);
    let rec_path = kometa_daemon::dvr_buf_text(eng.dvr.last_clip, eng.dvr.last_clip_len);
    verify_wav_file(rec_path);

    // 3. Manual DeckCueUri pre-loads standby Deck B and DeckSwap crossfades cleanly
    var cue_cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckCueUri, .. };
    kometa_ipc::ipc_set_text16(cue_cmd.text, cue_cmd.text_len, wav_b[..]);
    assert(eng.apply_cmd(cue_cmd));
    eng.export_snapshot(snap);
    assert(snap.cued_active && snap.active_deck == 0);
    assert(kometa_ipc::ipc_text(snap.cued_title, snap.cued_title_len) == "cue_b.wav");

    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckSwap, .. }));
    assert(eng.crossfading);
    let _ = pump_engine(eng, 20, 20);
    eng.export_snapshot(snap);
    assert(!snap.cued_active && snap.active_deck == 1);
    assert(kometa_ipc::ipc_text(snap.title, snap.title_len) == "cue_b.wav");
}

fn write_test_flac_4608_24bit(path: const u8[:], frame_count: i64) {
    var out: u8[>..] = [];
    out.append("fLaC");
    // STREAMINFO (34 bytes, last=1): min/max block = 4608, 44100 Hz, 2 ch, 24 bps.
    out.push(0x80);
    out.push(0x00);
    out.push(0x00);
    out.push(34);
    out.push(0x12);
    out.push(0x00);
    out.push(0x12);
    out.push(0x00);
    for _ in 6 { out.push(0); }
    let packed_hdr: u32 = ((44100 as u32) << 12) | ((1 as u32) << 9) | ((23 as u32) << 4);
    binary::write_u32be(out, packed_hdr);
    let total_samples = (frame_count * 4608) as! u32;
    binary::write_u32be(out, total_samples);
    for _ in 16 { out.push(0); }

    for f in frame_count {
        let f_start = out.len;
        // 0xFF 0xF8: sync; 0x59: bs_code=5 (4608) | sr_code=9 (44100 Hz); 0x1C: 2ch | 24-bit
        out.push(0xFF);
        out.push(0xF8);
        out.push(0x59);
        out.push(0x1C);
        out.push((f & 0x7F) as! u8);
        out.push(kometa_codec::flac_crc8(out[f_start..out.len]));
        // Two CONSTANT 24-bit subframes (~-18 dBFS non-silent sample 1_000_000 = 0x0F4240).
        for _ in 2 {
            out.push(0x00);
            out.push(0x0F);
            out.push(0x42);
            out.push(0x40);
        }
        let crc16 = kometa_codec::flac_crc16(out[f_start..out.len]);
        out.push(((crc16 >> 8) & 0xFF) as! u8);
        out.push((crc16 & 0xFF) as! u8);
    }
    assert(write_file_atomic(path, out[..]));
}

fn test_flac_4608_24bit_playback() {
    let dir = str(".lit/cache/daemon_flac4608_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    let flac_path = str(dir[..], "/track_4608_24b.flac");
    write_test_flac_4608_24bit(flac_path[..], 12);

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    var oc = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(oc.text, oc.text_len, flac_path[..]);
    assert(eng.apply_cmd(oc));

    let played = pump_engine(eng, 40, 20);
    assert(played > 0);

    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.playing && !snap.paused);
    assert(snap.sample_rate == 44100 && snap.channels == 2);
    assert(snap.bit_depth == 24 && snap.bitrate_kbps > 0);
    assert(snap.duration_ms > 1000 && snap.position_ms > 0);
}

fn test_eq_mode_preserve_and_flatten() {
    let dir = str(".lit/cache/daemon_eq_pres_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    assert(eng.apply_apo_text("Preamp: -1.5 dB\nFilter 1: ON PK Fc 220 Hz Gain 5.0 dB Q 1.2\n", true));
    var flat_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqLoadPreset, .. };
    kometa_ipc::ipc_set_text16(flat_c.text, flat_c.text_len, "Flat");
    assert(eng.apply_cmd(flat_c));

    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 0 && snap.eq_band_count == 1);
    assert(snap.eq_bands[0].freq_hz > 219.0 && snap.eq_bands[0].freq_hz < 221.0);
    assert(snap.eq_bands[0].gain_db == 0.0 && snap.eq_preamp_db == 0.0);

    // Restore gain, cycle Parametric -> Graphic-10 -> Parametric -> original band survives via curve-preserving switch.
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd {
        kind:     kometa_ipc::DaemonCmdKind.EqSetBand, arg_i64: 0, arg_bool: true,
        arg_u8_b: 0, arg_u8_c: 5, arg_f64: 220.0, arg_f32: 1.2, arg_f64_b: 5.0, ..
    }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetAutoPreamp, arg_bool: true, .. }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetMode, arg_u8: 1, .. }));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 1 && eng.cfg.eq_mode == 1 && snap.eq_band_count == 10);
    assert(snap.eq_preamp_db <= eng.eq.safe_preset_preamp_db() + 0.001);
    assert(snap.eq_bands[3].gain_db > 0.5);

    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetMode, arg_u8: 0, .. }));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 0 && snap.eq_band_count == 1);
    assert(snap.eq_bands[0].freq_hz > 219.0 && snap.eq_bands[0].freq_hz < 221.0);
    assert(snap.eq_bands[0].gain_db == 5.0);

    // EqLoadPreset keeps active mode (Parametric, Graphic15, Graphic31) and never raises preamp above safe_preset_preamp_db().
    var warm_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqLoadPreset, .. };
    kometa_ipc::ipc_set_text16(warm_c.text, warm_c.text_len, "Warm");
    assert(eng.apply_cmd(warm_c));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 0 && eng.cfg.eq_mode == 0);
    assert(kometa_ipc::ipc_text(snap.eq_preset, snap.eq_preset_len) == "Warm");
    assert(snap.eq_preamp_db <= eng.eq.safe_preset_preamp_db() + 0.001);

    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetMode, arg_u8: 2, .. }));
    assert(eng.apply_cmd(warm_c));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 2 && snap.eq_band_count == 15);
    assert(snap.eq_preamp_db <= eng.eq.safe_preset_preamp_db() + 0.001);

    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetMode, arg_u8: 3, .. }));
    var vocal_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqLoadPreset, .. };
    kometa_ipc::ipc_set_text16(vocal_c.text, vocal_c.text_len, "Vocal");
    assert(eng.apply_cmd(vocal_c));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 3 && snap.eq_band_count == 31);
    assert(snap.eq_preamp_db <= eng.eq.safe_preset_preamp_db() + 0.001);

    // Switch back to Parametric via curve-preserving switch and test EqResetFlat.
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetMode, arg_u8: 0, .. }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqResetFlat, .. }));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 0 && snap.eq_band_count >= 1 && snap.eq_bands[0].gain_db == 0.0);

    // apply_apo_text from Warm Graphic-10 fails closed on invalid text and clears preset/mode on valid import.
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetMode, arg_u8: 1, .. }));
    assert(eng.apply_cmd(warm_c));
    assert(!eng.apply_apo_text("Filter 1: ON BOGUS Fc 1000 Hz Gain 2 dB\n", true));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 1 && kometa_ipc::ipc_text(snap.eq_preset, snap.eq_preset_len) == "Warm");
    assert(eng.apply_apo_text("Preamp: -1.0 dB\nFilter 1: ON PK Fc 650 Hz Gain 2.0 dB Q 1.2\n", true));
    eng.export_snapshot(snap);
    assert(snap.eq_mode == 0 && eng.cfg.eq_mode == 0);
    assert(snap.eq_preset_len == 0 && eng.cfg.active_preset_len == 0);
}

fn write_test_mp3_with_id3(path: const u8[:], frame_count: i64) {
    var out: u8[>..] = [];
    // Minimal 10-byte ID3v2.3 header with 16-byte padding payload.
    out.append("ID3");
    out.push(3);
    out.push(0);
    out.push(0);
    out.push(0);
    out.push(0);
    out.push(0);
    out.push(16);
    for _ in 16 { out.push(0); }
    // Valid MPEG-1 Layer III 128 kbps 44100 Hz stereo frame = 417 bytes.
    for _ in frame_count {
        out.push(0xFF);
        out.push(0xFB);
        out.push(0x90);
        out.push(0x00);
        for _ in 413 { out.push(0); }
    }
    assert(write_file_atomic(path, out[..]));
}

fn test_utf8_cyrillic_and_em_dash_local_paths() {
    let base = str(".lit/cache/daemon_utf8_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(base[..]));

    // Subdirectory and filenames mixing ASCII, U+2014 em-dash '—', and Cyrillic (regression for CreateFileA ACP failure).
    let sub = str(base[..], "/Мои — Треки");
    assert(make_dir(sub[..]));
    let flac_path = str(sub[..], "/CREAM SODA — ГЛАМУР.flac");
    let mp3_path = str(sub[..], "/HLEB - Чай, сахар.mp3");
    write_test_flac_4608_24bit(flac_path[..], 10);
    write_test_mp3_with_id3(mp3_path[..], 24);

    // Invalid UTF-8 and missing paths must fail closed in kometa_ipc::file_open.
    let bad_utf8: u8[4] = [0xFF, 0xFE, 0x2E, 0x66];
    let _, ok_bad = kometa_ipc::file_open(bad_utf8[..]);
    assert(!ok_bad);
    let _, ok_miss = kometa_ipc::file_open(str(sub[..], "/missing — нет.flac"));
    assert(!ok_miss);

    let mf, ok_mf = kometa_ipc::file_open(flac_path[..]);
    assert(ok_mf && mf.size > 40);
    var head: u8[4] = [0; 4];
    let rn, ok_r = kometa_ipc::file_read(mf, 0, head[..]);
    assert(ok_r && rn == 4 && head[0] == 'f' && head[1] == 'L' && head[2] == 'a' && head[3] == 'C');
    kometa_ipc::file_close(mf);

    var dur_flac:   i64     = 0;
    var title_flac: u8[>..] = [];
    assert(kometa_daemon::ingest_probe_local_info(flac_path[..], dur_flac, title_flac));
    assert(dur_flac > 900 && title_flac[..] == "CREAM SODA — ГЛАМУР.flac");

    var dur_mp3:   i64     = 0;
    var title_mp3: u8[>..] = [];
    assert(kometa_daemon::ingest_probe_local_info(mp3_path[..], dur_mp3, title_mp3));
    assert(dur_mp3 > 400 && title_mp3[..] == "HLEB - Чай, сахар.mp3");

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(base[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    var cmd_flac = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(cmd_flac.text, cmd_flac.text_len, flac_path[..]);
    assert(eng.apply_cmd(cmd_flac));
    let played = pump_engine(eng, 30, 20);
    assert(played > 0);

    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.playing && !snap.paused && snap.sample_rate == 44100 && snap.last_error_len == 0);
    assert(kometa_ipc::ipc_text(snap.uri, snap.uri_len) == flac_path[..]);

    var cmd_mp3 = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(cmd_mp3.text, cmd_mp3.text_len, mp3_path[..]);
    assert(eng.apply_cmd(cmd_mp3));
    let played_mp3 = pump_engine(eng, 20, 20);
    assert(played_mp3 > 0);
    eng.export_snapshot(snap);
    assert(snap.playing && snap.sample_rate == 44100 && snap.last_error_len == 0);
    assert(snap.bit_depth == 0 && snap.bitrate_kbps == 128);
    assert(kometa_ipc::ipc_text(snap.uri, snap.uri_len) == mp3_path[..]);
}

fn m4a_push_be32(out: u8[>..]&, v: u32) {
    binary::write_u32be(out, v);
}

fn m4a_push_be16(out: u8[>..]&, v: u16) {
    binary::write_u16be(out, v);
}

fn m4a_begin(out: u8[>..]&, tag: const u8[:]) -> i64 {
    let start = out.len;
    m4a_push_be32(out, 0);
    out.append(tag);
    return start;
}

fn m4a_end(out: u8[>..]&, start: i64) {
    let sz = (out.len - start) as! u32;
    out[start] = ((sz >> 24) & 0xFF) as! u8;
    out[start + 1] = ((sz >> 16) & 0xFF) as! u8;
    out[start + 2] = ((sz >> 8) & 0xFF) as! u8;
    out[start + 3] = (sz & 0xFF) as! u8;
}

fn m4a_fullbox(out: u8[>..]&) {
    m4a_push_be32(out, 0);
}

fn write_test_m4a_stage2(
    path:        const u8[:],
    drm_enca:    bool,
    covr_bytes:  i64,
    pcm_frames:  i64,
    sample_rate: u32,
) {
    var out: u8[>..] = [];
    let ft = m4a_begin(out, "ftyp");
    out.append("M4A ");
    m4a_push_be32(out, 0);
    out.append("M4A isom");
    m4a_end(out, ft);

    let mv = m4a_begin(out, "moov");
    let mh = m4a_begin(out, "mvhd");
    m4a_fullbox(out);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, sample_rate);
    m4a_push_be32(out, pcm_frames as! u32);
    m4a_push_be32(out, 0x00010000);
    m4a_push_be16(out, 0x0100);
    for _ in 70 { out.push(0); }
    m4a_push_be32(out, 2);
    m4a_end(out, mh);

    let tk = m4a_begin(out, "trak");
    let th = m4a_begin(out, "tkhd");
    out.push(0); out.push(0); out.push(0); out.push(7);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, 1);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, pcm_frames as! u32);
    for _ in 60 { out.push(0); }
    m4a_end(out, th);

    let md = m4a_begin(out, "mdia");
    let mdh = m4a_begin(out, "mdhd");
    m4a_fullbox(out);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, sample_rate);
    m4a_push_be32(out, pcm_frames as! u32);
    m4a_push_be16(out, 0x55C4);
    m4a_push_be16(out, 0);
    m4a_end(out, mdh);

    let hd = m4a_begin(out, "hdlr");
    m4a_fullbox(out);
    m4a_push_be32(out, 0);
    out.append("soun");
    for _ in 13 { out.push(0); }
    m4a_end(out, hd);

    let mf = m4a_begin(out, "minf");
    let sb = m4a_begin(out, "stbl");
    let sd = m4a_begin(out, "stsd");
    m4a_fullbox(out);
    m4a_push_be32(out, 1);
    let ent = m4a_begin(out, if drm_enca { "enca" } else { "sowt" });
    for _ in 6 { out.push(0); }
    m4a_push_be16(out, 1);
    for _ in 8 { out.push(0); }
    m4a_push_be16(out, 2);
    m4a_push_be16(out, 16);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, sample_rate << 16);
    if drm_enca {
        let sinf = m4a_begin(out, "sinf");
        let frma = m4a_begin(out, "frma");
        out.append("mp4a");
        m4a_end(out, frma);
        m4a_end(out, sinf);
    }
    m4a_end(out, ent);
    m4a_end(out, sd);

    let tt = m4a_begin(out, "stts");
    m4a_fullbox(out);
    m4a_push_be32(out, 1);
    m4a_push_be32(out, 1);
    m4a_push_be32(out, pcm_frames as! u32);
    m4a_end(out, tt);

    let sc = m4a_begin(out, "stsc");
    m4a_fullbox(out);
    m4a_push_be32(out, 1);
    m4a_push_be32(out, 1);
    m4a_push_be32(out, 1);
    m4a_push_be32(out, 1);
    m4a_end(out, sc);

    let sz = m4a_begin(out, "stsz");
    m4a_fullbox(out);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, 1);
    m4a_push_be32(out, (pcm_frames * 4) as! u32);
    m4a_end(out, sz);

    let co = m4a_begin(out, "stco");
    m4a_fullbox(out);
    m4a_push_be32(out, 1);
    let co_patch = out.len;
    m4a_push_be32(out, 0);
    m4a_end(out, co);

    m4a_end(out, sb);
    m4a_end(out, mf);
    m4a_end(out, md);
    m4a_end(out, tk);

    if covr_bytes > 0 {
        let ud = m4a_begin(out, "udta");
        let mt = m4a_begin(out, "meta");
        m4a_fullbox(out);
        let il = m4a_begin(out, "ilst");
        let cv = m4a_begin(out, "covr");
        for _ in covr_bytes { out.push(0x5A); }
        m4a_end(out, cv);
        m4a_end(out, il);
        m4a_end(out, mt);
        m4a_end(out, ud);
    }
    m4a_end(out, mv);

    let dt = m4a_begin(out, "mdat");
    let mdat_off = out.len as! u32;
    out[co_patch] = ((mdat_off >> 24) & 0xFF) as! u8;
    out[co_patch + 1] = ((mdat_off >> 16) & 0xFF) as! u8;
    out[co_patch + 2] = ((mdat_off >> 8) & 0xFF) as! u8;
    out[co_patch + 3] = (mdat_off & 0xFF) as! u8;
    for _ in pcm_frames {
        binary::write_i16le(out, 12000);
        binary::write_i16le(out, -12000);
    }
    m4a_end(out, dt);
    assert(write_file_atomic(path, out[..]));
}

fn write_test_aiff_51(path: const u8[:], sample_rate: u32, frames: i64, amp: i16) {
    var out: u8[>..] = [];
    let ch:         i64 = 6;
    let ssnd_bytes: u32 = (frames * ch * 2) as! u32;
    let form_sz:    u32 = 4 + (8 + 18) + (8 + 8 + ssnd_bytes);
    out.append("FORM");
    m4a_push_be32(out, form_sz);
    out.append("AIFFCOMM");
    m4a_push_be32(out, 18);
    m4a_push_be16(out, ch as! u16);
    m4a_push_be32(out, frames as! u32);
    m4a_push_be16(out, 16);
    // IEEE 80-bit float for 48000 Hz: 0x400E 0xBB80 0000 0000 0000
    assert(sample_rate == 48000);
    m4a_push_be16(out, 0x400E);
    m4a_push_be16(out, 0xBB80);
    for _ in 6 { out.push(0); }
    out.append("SSND");
    m4a_push_be32(out, 8 + ssnd_bytes);
    m4a_push_be32(out, 0);
    m4a_push_be32(out, 0);
    for _ in frames {
        // L, R, C, LFE, Ls, Rs
        binary::write_i16be(out, amp);
        binary::write_i16be(out, -amp);
        binary::write_i16be(out, amp / 2);
        binary::write_i16be(out, 0);
        binary::write_i16be(out, amp / 4);
        binary::write_i16be(out, -(amp / 4));
    }
    assert(write_file_atomic(path, out[..]));
}

fn test_stage2_mp4_reject_large_moov_and_downmix() {
    let dir = str(".lit/cache/daemon_stage2_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));

    // 1. feeder_decode_step surfaces explicit MP4 `enca` DRM rejection instead of "Local file read error"
    let drm_path = str(dir[..], "/drm_track.m4a");
    write_test_m4a_stage2(drm_path[..], true, 0, 1024, 44100);
    var feeder = kometa_daemon::DeckFeeder { slot_id: 0, .. };
    assert(kometa_daemon::feeder_open_uri(feeder, drm_path[..]));
    var tmp_pcm: f32[512] = [0.0; 512];
    let _, dst_drm = kometa_daemon::feeder_decode_step(feeder, tmp_pcm[..]);
    assert(dst_drm == kometa::DeckSourceStatus.Error);
    assert(feeder.stream_err);
    assert(kometa_ipc::ipc_text(feeder.last_err, feeder.last_err_len) == "MP4 DRM encrypted (enca/drms)");
    kometa_daemon::feeder_close(feeder);

    // 2. ingest_probe_local_info succeeds on an .m4a with > 1.6 MiB embedded artwork (exercises Mp4MoovCompactor + max_iters=128)
    let big_art_path = str(dir[..], "/big_artwork.m4a");
    write_test_m4a_stage2(big_art_path[..], false, 1_700_000, 4800, 48000);
    var big_dur_ms: i64     = 0;
    var big_title:  u8[>..] = [];
    assert(kometa_daemon::ingest_probe_local_info(big_art_path[..], big_dur_ms, big_title));
    assert(big_dur_ms == 100 && big_title[..] == "big_artwork.m4a");

    // 3. Stage-2 format labels
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Pcm) == "PCM");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Aiff) == "AIFF");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Alac) == "ALAC");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Dsd) == "DSD");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Ac3) == "AC-3");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Eac3) == "E-AC-3");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.WavPack) == "WavPack");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Ape) == "APE");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Mpc) == "MPC");
    assert(kometa_daemon::engine_format_label(kometa_codec::AudioFormat.Wma) == "WMA");

    // 4. Multi-channel 5.1 AIFF plays downmixed to stereo in PlayerEngine with format label "AIFF"
    let aiff_51 = str(dir[..], "/surround51.aiff");
    write_test_aiff_51(aiff_51[..], 48000, 24000, 12000);
    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    var open_51 = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(open_51.text, open_51.text_len, aiff_51[..]);
    assert(eng.apply_cmd(open_51));
    let played = pump_engine(eng, 15, 10);
    assert(played > 0);
    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    assert(snap.playing && snap.last_error_len == 0);
    assert(snap.sample_rate == 48000 && snap.channels == 2 && snap.duration_ms == 500);
    assert(snap.bit_depth == 16 && snap.bitrate_kbps == 4608);
    assert(kometa_ipc::ipc_text(snap.format_name, snap.format_len) == "AIFF");
    var vis = kometa_ipc::DaemonVisPacket { .. };
    eng.export_vis(vis);
    assert(vis.playing && vis.l_peak_db > -40.0 && vis.r_peak_db > -40.0);

    // 5. PlayerEngine QueueOpenUri on DRM .m4a surfaces explicit reject reason in snapshot.last_error
    var open_drm = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(open_drm.text, open_drm.text_len, drm_path[..]);
    assert(eng.apply_cmd(open_drm));
    eng.export_snapshot(snap);
    assert(kometa_ipc::ipc_text(snap.last_error, snap.last_error_len) == "MP4 DRM encrypted (enca/drms)");
}

fn test_queue_revs_playlists_and_telemetry() {
    let dir = str(".lit/cache/daemon_pl_eng_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));

    let wav_path = str(dir[..], "/tel.wav");
    write_test_wav_i16(wav_path[..], 48000, 48000, 9000);

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    let r0 = snap.queue_rev;
    let p0 = snap.playlist_rev;
    assert(r0 >= 1 && p0 >= 1 && snap.active_playlist_len == 0);

    // 16-bit 48kHz stereo WAV reports exact bit_depth=16, bitrate_kbps=1536
    var open_wav = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(open_wav.text, open_wav.text_len, wav_path[..]);
    assert(eng.apply_cmd(open_wav));
    eng.export_snapshot(snap);
    assert(snap.bit_depth == 16 && snap.bitrate_kbps == 1536);
    assert(snap.queue_rev > r0);

    // Clear and add 24 tracks -> full queue export has all 24, snapshot window has 16
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueClear, .. }));
    eng.export_snapshot(snap);
    var last_qr = snap.queue_rev;
    for i in 24 {
        var add_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
        kometa_ipc::ipc_set_text16(add_c.text, add_c.text_len, str("track_", i, ".mp3")[..]);
        assert(eng.apply_cmd(add_c));
        eng.export_snapshot(snap);
        assert(snap.queue_rev > last_qr);
        last_qr = snap.queue_rev;
    }
    assert(snap.queue_count == 24 && snap.queue_window_len == 16);

    var qt = kometa_ipc::DaemonQueueText { .. };
    eng.export_queue_text(qt);
    var dec_items: kometa_ipc::QueueJsonItem[32] = [kometa_ipc::QueueJsonItem { .. }; 32];
    var q_rev:     u64                           = 0;
    var q_cur:     i64                           = -1;
    var q_tot:     i64                           = 0;
    var q_cnt:     i64                           = 0;
    assert(kometa_ipc::queue_json_decode(
        kometa_ipc::ipc_text(qt.data, qt.len),
        q_rev, q_cur, q_tot, dec_items[..], q_cnt,
    ));
    assert(q_rev == last_qr && q_cur == 0 && q_tot == 24 && q_cnt == 24);
    assert(kometa_ipc::ipc_text(dec_items[23].uri, dec_items[23].uri_len) == "track_23.mp3");

    // QueueMove bounds & queue_rev increment
    assert(!eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueMove, arg_i64: -1, arg_i64_b: 0, .. }));
    assert(!eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueMove, arg_i64: 0, arg_i64_b: 99, .. }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueMove, arg_i64: 23, arg_i64_b: 0, .. }));
    eng.export_snapshot(snap);
    assert(snap.queue_rev > last_qr);
    last_qr = snap.queue_rev;
    eng.export_queue_text(qt);
    assert(kometa_ipc::queue_json_decode(
        kometa_ipc::ipc_text(qt.data, qt.len),
        q_rev, q_cur, q_tot, dec_items[..], q_cnt,
    ));
    assert(kometa_ipc::ipc_text(dec_items[0].uri, dec_items[0].uri_len) == "track_23.mp3");

    // PlaylistSave -> PlaylistNew -> PlaylistLoad -> PlaylistDelete + path traversal rejection
    var pl_save = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistSave, .. };
    kometa_ipc::ipc_set_text16(pl_save.text, pl_save.text_len, "Favorites");
    assert(eng.apply_cmd(pl_save));
    eng.export_snapshot(snap);
    assert(snap.playlist_rev > p0);
    assert(kometa_ipc::ipc_text(snap.active_playlist, snap.active_playlist_len) == "Favorites");
    let p_after_save = snap.playlist_rev;

    // PlaylistNew & PlaylistNewPreserve create empty playlist files WITHOUT clearing active queue.
    var pl_new = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistNew, .. };
    kometa_ipc::ipc_set_text16(pl_new.text, pl_new.text_len, "Fresh");
    assert(eng.apply_cmd(pl_new));
    eng.export_snapshot(snap);
    assert(snap.queue_count == 24 && snap.queue_idx == 1);
    assert(snap.queue_rev == last_qr && snap.playlist_rev > p_after_save);
    assert(kometa_ipc::ipc_text(snap.active_playlist, snap.active_playlist_len) == "Favorites");

    var pl_pres = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistNewPreserve, .. };
    kometa_ipc::ipc_set_text16(pl_pres.text, pl_pres.text_len, "Ambient");
    assert(eng.apply_cmd(pl_pres));
    eng.export_snapshot(snap);
    assert(snap.queue_count == 24 && snap.playlist_rev > p_after_save + 1);

    // Explicit PlaylistLoad("Fresh") replaces the queue with Fresh (0 tracks).
    var pl_load_fresh = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistLoad, .. };
    kometa_ipc::ipc_set_text16(pl_load_fresh.text, pl_load_fresh.text_len, "Fresh");
    assert(eng.apply_cmd(pl_load_fresh));
    eng.export_snapshot(snap);
    assert(snap.queue_count == 0 && snap.queue_idx == -1 && !snap.playing);
    assert(snap.queue_rev > last_qr);
    assert(kometa_ipc::ipc_text(snap.active_playlist, snap.active_playlist_len) == "Fresh");
    last_qr = snap.queue_rev;

    // Path traversal rejected on all playlist commands
    var pl_bad = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistLoad, .. };
    kometa_ipc::ipc_set_text16(pl_bad.text, pl_bad.text_len, "../evil");
    assert(!eng.apply_cmd(pl_bad));
    kometa_ipc::ipc_set_text16(pl_bad.text, pl_bad.text_len, "../evil.m3u8");
    assert(!eng.apply_cmd(pl_bad));
    pl_bad.kind = kometa_ipc::DaemonCmdKind.PlaylistSave;
    assert(!eng.apply_cmd(pl_bad));
    pl_bad.kind = kometa_ipc::DaemonCmdKind.PlaylistNew;
    assert(!eng.apply_cmd(pl_bad));
    pl_bad.kind = kometa_ipc::DaemonCmdKind.PlaylistNewPreserve;
    assert(!eng.apply_cmd(pl_bad));
    pl_bad.kind = kometa_ipc::DaemonCmdKind.PlaylistDelete;
    assert(!eng.apply_cmd(pl_bad));

    // Reload Favorites restores all 24 tracks & active_playlist
    var pl_load = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistLoad, .. };
    kometa_ipc::ipc_set_text16(pl_load.text, pl_load.text_len, "Favorites");
    assert(eng.apply_cmd(pl_load));
    eng.export_snapshot(snap);
    assert(snap.queue_count == 24 && snap.queue_idx == 0 && snap.queue_rev > last_qr);
    assert(kometa_ipc::ipc_text(snap.active_playlist, snap.active_playlist_len) == "Favorites");

    // Local .m3u8 file via QueueAddUri appends entries
    let ext_m3u = str(dir[..], "/extra.m3u8");
    assert(write_file_atomic(ext_m3u[..], "#EXTM3U\n#EXTINF:45,Bonus Track\nbonus.mp3\n"));
    var add_m3u = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
    kometa_ipc::ipc_set_text16(add_m3u.text, add_m3u.text_len, ext_m3u[..]);
    assert(eng.apply_cmd(add_m3u));
    eng.export_snapshot(snap);
    assert(snap.queue_count == 25);

    // Delete active playlist clears active_playlist
    var pl_del = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistDelete, .. };
    kometa_ipc::ipc_set_text16(pl_del.text, pl_del.text_len, "Favorites");
    assert(eng.apply_cmd(pl_del));
    eng.export_snapshot(snap);
    assert(snap.active_playlist_len == 0);

    var plist = kometa_ipc::DaemonPlaylistList { .. };
    eng.export_playlists(plist);
    assert(plist.count == 2);
    assert(kometa_ipc::ipc_text(plist.names[0][..], plist.lens[0]) == "Ambient");
    assert(kometa_ipc::ipc_text(plist.names[1][..], plist.lens[1]) == "Fresh");
}

fn write_test_sq_wav(path: const u8[:], sample_rate: u32, frames: i64, amp: i16, lead_sil: i64) {
    var out: u8[>..] = [];
    let data_bytes = (frames * 4) as! u32;
    out.append("RIFF");
    binary::write_u32le(out, 36 + data_bytes);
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
    for f in frames {
        var v: i16 = 0;
        if f >= lead_sil {
            v = if ((f / 50) & 1) == 0 { amp } else { -amp };
        }
        binary::write_i16le(out, v);
        binary::write_i16le(out, v);
    }
    assert(write_file_atomic(path, out[..]));
}

fn measure_sink_mean_sq(eng: kometa_daemon::PlayerEngine&, steps: i64, dt_ms: i64) -> f64, i64 {
    var changed = false;
    var sum_sq:   f64       = 0.0;
    var total_fr: i64       = 0;
    var buf:      f32[4096] = [0.0; 4096];
    for _ in steps {
        let _ = eng.step_tick(dt_ms, changed);
        loop {
            let n = eng.sink.read_f32(buf[..]);
            if n <= 0 { break; }
            total_fr += n;
            for i in (n * 2) {
                let s = buf[i] as f64;
                sum_sq += s * s;
            }
        }
    }
    let mean_sq = if total_fr > 0 { sum_sq / (total_fr * 2) } else { 0.0 };
    return mean_sq, total_fr;
}

fn test_repeat_gain_and_lufs_consistency() {
    let dir = str(".lit/cache/daemon_rep_gain_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir[..]));
    let wav_p = str(dir[..], "/sq5s.wav");
    write_test_sq_wav(wav_p[..], 44100, 44100 * 5, 22000, 2205);

    var eng = kometa_daemon::PlayerEngine { .. };
    assert(eng.init(dir[..], kometa_audio::AudioBackend.Null));
    defer eng.shutdown();

    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfade, arg_i64: 500, arg_u8: 0, .. }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetSilenceTrim, arg_bool: true, .. }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetRepeat, arg_u8: 1, .. }));

    // 1. With lufs_norm = false, repeat-one crossfade must preserve exact unity gain across decks
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetLufsNorm, arg_bool: false, .. }));
    var open_c = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
    kometa_ipc::ipc_set_text16(open_c.text, open_c.text_len, wav_p[..]);
    assert(eng.apply_cmd(open_c));

    let _, _ = measure_sink_mean_sq(eng, 120, 10);
    let ms_init_off, fr_init_off = measure_sink_mean_sq(eng, 80, 10);
    assert(fr_init_off > 0 && ms_init_off > 0.3);

    var buf: f32[4096] = [0.0; 4096];
    var changed = false;
    var swapped_off = false;
    for _ in 500 {
        let _ = eng.step_tick(10, changed);
        loop {
            let n = eng.sink.read_f32(buf[..]);
            if n <= 0 { break; }
        }
        if eng.active_deck == 1 && !eng.crossfading {
            swapped_off = true;
            break;
        }
    }
    assert(swapped_off);
    let _, _ = measure_sink_mean_sq(eng, 70, 10);
    let ms_rep_off, fr_rep_off = measure_sink_mean_sq(eng, 80, 10);
    assert(fr_rep_off > 0);
    let diff_off = if ms_init_off > ms_rep_off { ms_init_off - ms_rep_off } else { ms_rep_off - ms_init_off };
    assert(diff_off < 0.001);

    // 2. With lufs_norm = true, initial play, repeat, and manual restart must converge to the same loudness
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetLufsNorm, arg_bool: true, .. }));
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueJumpIndex, arg_i64: 0, .. }));

    let _, _ = measure_sink_mean_sq(eng, 200, 10);
    let ms_init_on, fr_init_on = measure_sink_mean_sq(eng, 80, 10);
    assert(fr_init_on > 0 && ms_init_on < ms_init_off * 0.5);
    assert(eng.deck_a.target_gain < 0.6);

    var swapped_on = false;
    for _ in 500 {
        let _ = eng.step_tick(10, changed);
        loop {
            let n = eng.sink.read_f32(buf[..]);
            if n <= 0 { break; }
        }
        if eng.active_deck == 1 && !eng.crossfading {
            swapped_on = true;
            break;
        }
    }
    assert(swapped_on);
    let _, _ = measure_sink_mean_sq(eng, 150, 10);
    let ms_rep_on, fr_rep_on = measure_sink_mean_sq(eng, 80, 10);
    assert(fr_rep_on > 0);
    let ratio = ms_rep_on / ms_init_on;
    assert(ratio > 0.90 && ratio < 1.10);

    // Turning lufs_norm OFF mid-playback immediately restores unity gain on the active repeated deck
    assert(eng.apply_cmd(kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetLufsNorm, arg_bool: false, .. }));
    let _, _ = measure_sink_mean_sq(eng, 10, 10);
    let ms_restored, fr_restored = measure_sink_mean_sq(eng, 80, 10);
    assert(fr_restored > 0 && ms_restored > ms_init_off * 0.95);
    assert(eng.deck_b.target_gain == 1.0);
}

fn main() {
    test_icy_head_normalization();
    test_local_mmap_playback_and_seek();
    test_generator_eq_and_limiter();
    test_dual_deck_equal_power_crossfade();
    test_phase3_regressions();
    test_step1_reconnect_ssrf_and_trim();
    test_step2_probe_resume_and_gapless();
    test_step3_dvr_clip_rec_and_cue_swap();
    test_flac_4608_24bit_playback();
    test_eq_mode_preserve_and_flatten();
    test_utf8_cyrillic_and_em_dash_local_paths();
    test_stage2_mp4_reject_large_moov_and_downmix();
    test_queue_revs_playlists_and_telemetry();
    test_repeat_gain_and_lufs_consistency();
    print("daemon engine tests ok\n");
}
