// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Binary VIS1/VIS2 telemetry packet codec and JSON serializers for DaemonCmd, state, and presets.
namespace kometa_ipc;

import std;
import binary;
import json;

const CMD_COUNT: i64 = 54;

const CMD_NAMES: const u8[:][54] = [
    "none", "play", "pause", "toggle", "next", "prev",
    "seek_abs_ms", "seek_rel_ms", "volume", "volume_rel", "rate",
    "pitch", "crossfade", "crossfade_curve", "silence_trim", "repeat",
    "shuffle", "lufs", "limiter", "vis_tap", "eq_bypass",
    "eq_preamp", "eq_auto_preamp", "eq_mode", "eq_band", "eq_graphic",
    "eq_flat", "eq_preset_load", "eq_preset_save", "eq_preset_del",
    "open", "add", "q_remove", "q_move", "q_clear",
    "q_jump", "gen_start", "gen_stop", "rec_toggle", "clip",
    "cue", "swap", "quit",
    "playlist_load", "playlist_save", "playlist_new", "playlist_delete",
    "src_activate", "src_deactivate", "src_restart",
    "out_device", "refresh_devices", "playlist_new_preserve", "src_ui",
];

const CMD_KINDS: DaemonCmdKind[54] = [
    DaemonCmdKind.None, DaemonCmdKind.Play, DaemonCmdKind.Pause,
    DaemonCmdKind.Toggle, DaemonCmdKind.Next, DaemonCmdKind.Prev,
    DaemonCmdKind.SeekAbsMs, DaemonCmdKind.SeekRelMs, DaemonCmdKind.SetVolume,
    DaemonCmdKind.SetVolumeRel, DaemonCmdKind.SetRate, DaemonCmdKind.SetPitchPreserve,
    DaemonCmdKind.SetCrossfade, DaemonCmdKind.SetCrossfadeCurve, DaemonCmdKind.SetSilenceTrim,
    DaemonCmdKind.SetRepeat, DaemonCmdKind.SetShuffle, DaemonCmdKind.SetLufsNorm,
    DaemonCmdKind.SetLimiter, DaemonCmdKind.SetVisTapPreEq, DaemonCmdKind.EqSetBypass,
    DaemonCmdKind.EqSetPreamp, DaemonCmdKind.EqSetAutoPreamp, DaemonCmdKind.EqSetMode,
    DaemonCmdKind.EqSetBand, DaemonCmdKind.EqSetGraphicBand, DaemonCmdKind.EqResetFlat,
    DaemonCmdKind.EqLoadPreset, DaemonCmdKind.EqSavePreset, DaemonCmdKind.EqDeletePreset,
    DaemonCmdKind.QueueOpenUri, DaemonCmdKind.QueueAddUri, DaemonCmdKind.QueueRemoveAt,
    DaemonCmdKind.QueueMove, DaemonCmdKind.QueueClear, DaemonCmdKind.QueueJumpIndex,
    DaemonCmdKind.GeneratorStart, DaemonCmdKind.GeneratorStop,
    DaemonCmdKind.RecordToggle, DaemonCmdKind.SaveClip,
    DaemonCmdKind.DeckCueUri, DaemonCmdKind.DeckSwap,
    DaemonCmdKind.Quit,
    DaemonCmdKind.PlaylistLoad, DaemonCmdKind.PlaylistSave,
    DaemonCmdKind.PlaylistNew, DaemonCmdKind.PlaylistDelete,
    DaemonCmdKind.SourceActivate, DaemonCmdKind.SourceDeactivate, DaemonCmdKind.SourceRestart,
    DaemonCmdKind.SetOutputDevice, DaemonCmdKind.RefreshAudioDevices,
    DaemonCmdKind.PlaylistNewPreserve, DaemonCmdKind.SourceUiAction,
];

fn cmd_kind_name(k: DaemonCmdKind) -> const u8[:] {
    for i in CMD_COUNT {
        if CMD_KINDS[i] == k { return CMD_NAMES[i]; }
    }
    return "none";
}

fn cmd_kind_from_name(s: const u8[:]) -> DaemonCmdKind, bool {
    for i in CMD_COUNT {
        if CMD_NAMES[i] == s { return CMD_KINDS[i], true; }
    }
    return DaemonCmdKind.None, false;
}

inline fn json_kv_str(out: u8[>..]&, comma: bool, key: const u8[:], val: const u8[:]) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_string(out, val);
}

inline fn json_kv_bool(out: u8[>..]&, comma: bool, key: const u8[:], val: bool) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_bool(out, val);
}

inline fn json_kv_int(out: u8[>..]&, comma: bool, key: const u8[:], val: i64) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_int(out, val);
}

inline fn json_kv_num(out: u8[>..]&, comma: bool, key: const u8[:], val: f64) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_number(out, val);
}

// Encodes `pkt` as a compact binary `VIS2` frame suitable for 30-60 FPS WS streaming.
//
// Example:
//     var pkt = kometa_ipc::DaemonVisPacket { band_count: 32, .. };
//     var raw: u8[>..] = [];
//     assert(kometa_ipc::vis_encode(pkt, raw));
fn vis_encode(pkt: const DaemonVisPacket&, out: u8[>..]&) -> bool {
    out.clear();
    out.append(VIS2_MAGIC);
    binary::write_u8(out, VIS2_VERSION);
    let flags: u8 = (if pkt.playing { 1 } else { 0 })
        | (if pkt.paused { 2 } else { 0 })
        | (if pkt.crossfading { 4 } else { 0 })
        | (if pkt.clip_l { 8 } else { 0 })
        | (if pkt.clip_r { 16 } else { 0 })
        | (if pkt.lim_active { 32 } else { 0 });
    binary::write_u8(out, flags);
    let n_bands = clamp(pkt.band_count as i64, 0, VIS_BAND_CAP);
    let n_scope = clamp(pkt.scope_len as i64, 0, VIS_SCOPE_CAP);
    let n_gonio = clamp(pkt.gonio_len as i64, 0, VIS_GONIO_CAP);
    let n_pcm = clamp(pkt.pcm_len as i64, 0, VIS_PCM_CAP);
    guard n_bands >= 0 && n_bands <= pkt.levels_q.len && n_bands <= pkt.peaks_q.len &&
          n_bands <= pkt.levels_l_q.len && n_bands <= pkt.levels_r_q.len &&
          n_bands <= pkt.levels_mid_q.len && n_bands <= pkt.levels_side_q.len &&
          n_scope >= 0 && n_scope <= pkt.scope_q.len && n_scope <= pkt.scope_r_q.len &&
          n_gonio >= 0 && n_gonio <= pkt.gonio_x.len && n_gonio <= pkt.gonio_y.len &&
          n_pcm >= 0 && n_pcm <= pkt.pcm_l_q.len && n_pcm <= pkt.pcm_r_q.len else {
        return false;
    }
    binary::write_u8(out, n_bands as! u8);
    binary::write_u8(out, n_scope as! u8);
    binary::write_u8(out, n_gonio as! u8);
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
    for i in n_bands { binary::write_u8(out, pkt.levels_q[i]); }
    for i in n_bands { binary::write_u8(out, pkt.peaks_q[i]); }
    for i in n_scope { binary::write_i8(out, pkt.scope_q[i]); }
    for i in n_gonio { binary::write_i8(out, pkt.gonio_x[i]); }
    for i in n_gonio { binary::write_i8(out, pkt.gonio_y[i]); }

    binary::write_u8(out, pkt.bass_energy);
    binary::write_u8(out, pkt.mid_energy);
    binary::write_u8(out, pkt.high_energy);
    binary::write_u8(out, pkt.beat_pulse);
    binary::write_u16le(out, n_pcm as! u16);
    for i in n_bands { binary::write_u8(out, pkt.levels_l_q[i]); }
    for i in n_bands { binary::write_u8(out, pkt.levels_r_q[i]); }
    for i in n_bands { binary::write_u8(out, pkt.levels_mid_q[i]); }
    for i in n_bands { binary::write_u8(out, pkt.levels_side_q[i]); }
    for i in n_scope { binary::write_i8(out, pkt.scope_r_q[i]); }
    for i in n_pcm { binary::write_i16le(out, pkt.pcm_l_q[i]); }
    for i in n_pcm { binary::write_i16le(out, pkt.pcm_r_q[i]); }
    return true;
}

// Decodes a binary `VIS1` or `VIS2` frame into `out`; validates magic, version, and exact bounds.
// Legacy `VIS1` frames leave stereo/PCM `VIS2` fields zero-initialized.
//
// Example:
//     var pkt = kometa_ipc::DaemonVisPacket { .. };
//     assert(kometa_ipc::vis_decode(raw, pkt));
fn vis_decode(raw: const u8[:], out: DaemonVisPacket&) -> bool {
    out = DaemonVisPacket { .. };
    var committed = false;
    defer if !committed { out = DaemonVisPacket { .. }; }

    var r = binary::reader(raw);
    let magic, ok_m = binary::read_bytes(r, 4);
    let ver, ok_v = binary::read_u8(r);
    let flags, ok_f = binary::read_u8(r);
    let n_b, ok_b = binary::read_u8(r);
    let n_s, ok_s = binary::read_u8(r);
    let n_g, ok_g = binary::read_u8(r);
    guard ok_m && ok_v && ok_f && ok_b && ok_s && ok_g else { return false; }

    let is_v1 = magic == VIS1_MAGIC && ver == VIS1_VERSION;
    let is_v2 = magic == VIS2_MAGIC && ver == VIS2_VERSION;
    guard is_v1 || is_v2 else { return false; }
    guard n_b <= VIS_BAND_CAP && n_s <= VIS_SCOPE_CAP && n_g <= VIS_GONIO_CAP else {
        return false;
    }

    out.playing = (flags & 1) != 0;
    out.paused = (flags & 2) != 0;
    out.crossfading = (flags & 4) != 0;
    out.clip_l = (flags & 8) != 0;
    out.clip_r = (flags & 16) != 0;
    out.lim_active = (flags & 32) != 0;
    out.band_count = n_b;
    out.scope_len = n_s;
    out.gonio_len = n_g;

    var ok = false;
    out.seq, ok = binary::read_u64le(r); guard ok else { return false; }
    out.position_ms, ok = binary::read_u64le(r); guard ok else { return false; }
    out.duration_ms, ok = binary::read_u64le(r); guard ok else { return false; }
    out.crossfade_a, ok = binary::read_f32le(r); guard ok else { return false; }
    out.l_peak_db, ok = binary::read_f32le(r); guard ok else { return false; }
    out.r_peak_db, ok = binary::read_f32le(r); guard ok else { return false; }
    out.l_rms_db, ok = binary::read_f32le(r); guard ok else { return false; }
    out.r_rms_db, ok = binary::read_f32le(r); guard ok else { return false; }
    out.l_hold_db, ok = binary::read_f32le(r); guard ok else { return false; }
    out.r_hold_db, ok = binary::read_f32le(r); guard ok else { return false; }
    out.lufs_s_db, ok = binary::read_f32le(r); guard ok else { return false; }
    out.correlation, ok = binary::read_f32le(r); guard ok else { return false; }
    out.balance, ok = binary::read_f32le(r); guard ok else { return false; }

    for i in (n_b as i64) { out.levels_q[i], ok = binary::read_u8(r); guard ok else { return false; } }
    for i in (n_b as i64) { out.peaks_q[i], ok = binary::read_u8(r); guard ok else { return false; } }
    for i in (n_s as i64) { out.scope_q[i], ok = binary::read_i8(r); guard ok else { return false; } }
    for i in (n_g as i64) { out.gonio_x[i], ok = binary::read_i8(r); guard ok else { return false; } }
    for i in (n_g as i64) { out.gonio_y[i], ok = binary::read_i8(r); guard ok else { return false; } }

    if is_v2 {
        out.bass_energy, ok = binary::read_u8(r); guard ok else { return false; }
        out.mid_energy, ok = binary::read_u8(r); guard ok else { return false; }
        out.high_energy, ok = binary::read_u8(r); guard ok else { return false; }
        out.beat_pulse, ok = binary::read_u8(r); guard ok else { return false; }
        let n_pcm, ok_p = binary::read_u16le(r);
        guard ok_p && n_pcm <= VIS_PCM_CAP else { return false; }
        out.pcm_len = n_pcm;
        for i in (n_b as i64) { out.levels_l_q[i], ok = binary::read_u8(r); guard ok else { return false; } }
        for i in (n_b as i64) { out.levels_r_q[i], ok = binary::read_u8(r); guard ok else { return false; } }
        for i in (n_b as i64) { out.levels_mid_q[i], ok = binary::read_u8(r); guard ok else { return false; } }
        for i in (n_b as i64) { out.levels_side_q[i], ok = binary::read_u8(r); guard ok else { return false; } }
        for i in (n_s as i64) { out.scope_r_q[i], ok = binary::read_i8(r); guard ok else { return false; } }
        for i in (n_pcm as i64) { out.pcm_l_q[i], ok = binary::read_i16le(r); guard ok else { return false; } }
        for i in (n_pcm as i64) { out.pcm_r_q[i], ok = binary::read_i16le(r); guard ok else { return false; } }
    }

    guard r.pos == raw.len else { return false; }
    committed = true;
    return true;
}

// Serializes `cmd` to compact JSON for HTTP `POST /api/v1/cmd` or WebSocket dispatch.
fn cmd_to_json(cmd: const DaemonCmd&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "cmd", cmd_kind_name(cmd.kind));
    json_kv_int(out, true, "i64", cmd.arg_i64);
    json_kv_int(out, true, "i64_b", cmd.arg_i64_b);
    json_kv_num(out, true, "f64", cmd.arg_f64);
    json_kv_num(out, true, "f64_b", cmd.arg_f64_b);
    json_kv_num(out, true, "f32", cmd.arg_f32);
    json_kv_bool(out, true, "b", cmd.arg_bool);
    json_kv_int(out, true, "u8", cmd.arg_u8);
    json_kv_int(out, true, "u8_b", cmd.arg_u8_b);
    json_kv_int(out, true, "u8_c", cmd.arg_u8_c);
    json_kv_str(out, true, "text", ipc_text(cmd.text, cmd.text_len));
    out.push('}');
    return true;
}

// Parses JSON command payload into `out`; requires known `"cmd"` string field.
fn cmd_from_json(raw: const u8[:], out: DaemonCmd&) -> bool {
    out = DaemonCmd { .. };
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var has_cmd = false;
    var u8_seen = false;
    json::each_member(r) { key =>
        if key == "cmd" {
            let s = json::read_string(r, scratch);
            let k, ok = cmd_kind_from_name(s);
            if ok {
                out.kind = k;
                has_cmd = true;
            }
        } else if key == "i64" {
            out.arg_i64 = json::read_int(r);
        } else if key == "i64_b" {
            out.arg_i64_b = json::read_int(r);
        } else if key == "f64" {
            out.arg_f64 = json::read_number(r);
        } else if key == "f64_b" {
            out.arg_f64_b = json::read_number(r);
        } else if key == "f32" {
            out.arg_f32 = json::read_number(r) as! f32;
        } else if key == "b" {
            out.arg_bool = json::read_bool(r);
        } else if key == "u8" {
            out.arg_u8 = clamp(json::read_int(r), 0, 255) as! u8;
            u8_seen = true;
        } else if key == "u8_b" {
            out.arg_u8_b = clamp(json::read_int(r), 0, 255) as! u8;
        } else if key == "u8_c" {
            out.arg_u8_c = clamp(json::read_int(r), 0, 255) as! u8;
        } else if key == "text" {
            let txt = json::read_string(r, scratch);
            ipc_set_text16(out.text, out.text_len, txt);
        } else {
            json::skip(r);
        }
    };
    if out.kind == DaemonCmdKind.SetCrossfade && !u8_seen {
        out.arg_u8 = 255;
    }
    return json::finish(r) && has_cmd;
}

// Serializes `snap` to JSON for HTTP `/api/v1/state` and WebSocket `state` broadcasts.
fn snapshot_to_json(snap: const DaemonStateSnapshot&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_int(out, false, "ver", snap.state_ver as! i64);
    json_kv_bool(out, true, "playing", snap.playing);
    json_kv_bool(out, true, "paused", snap.paused);
    json_kv_bool(out, true, "xfade", snap.crossfading);
    json_kv_num(out, true, "xf_a", snap.crossfade_alpha);
    json_kv_int(out, true, "deck", snap.active_deck);
    json_kv_int(out, true, "pos_ms", snap.position_ms as! i64);
    json_kv_int(out, true, "dur_ms", snap.duration_ms as! i64);
    json_kv_bool(out, true, "seekable", snap.seekable);
    json_kv_bool(out, true, "live", snap.is_live);
    json_kv_num(out, true, "vol", snap.volume);
    json_kv_num(out, true, "rate", snap.playback_rate);
    json_kv_bool(out, true, "pitch", snap.pitch_preserve);
    json_kv_int(out, true, "repeat", snap.repeat_mode);
    json_kv_bool(out, true, "shuffle", snap.shuffle);
    json_kv_int(out, true, "xf_ms", snap.crossfade_ms);
    json_kv_int(out, true, "xf_curve", snap.crossfade_curve);
    json_kv_bool(out, true, "trim", snap.silence_trim);
    json_kv_num(out, true, "trim_db", snap.silence_trim_db);
    json_kv_bool(out, true, "lufs", snap.lufs_norm);
    json_kv_bool(out, true, "limiter", snap.limiter_enabled);
    json_kv_bool(out, true, "vis_pre", snap.vis_tap_pre_eq);
    json_kv_bool(out, true, "gen_on", snap.gen_active);
    json_kv_int(out, true, "gen_k", snap.gen_kind);
    json_kv_num(out, true, "gen_hz", snap.gen_freq_hz);
    json_kv_num(out, true, "gen_db", snap.gen_gain_db);
    json_kv_int(out, true, "sr", snap.sample_rate);
    json_kv_int(out, true, "ch", snap.channels);
    json_kv_str(out, true, "fmt", ipc_text(snap.format_name, snap.format_len));
    json_kv_str(out, true, "title", ipc_text(snap.title, snap.title_len));
    json_kv_str(out, true, "uri", ipc_text(snap.uri, snap.uri_len));
    json_kv_str(out, true, "icy", ipc_text(snap.icy_title, snap.icy_title_len));
    json_kv_int(out, true, "eq_mode", snap.eq_mode);
    json_kv_bool(out, true, "eq_byp", snap.eq_bypass);
    json_kv_num(out, true, "eq_pre", snap.eq_preamp_db);
    json_kv_bool(out, true, "eq_auto", snap.eq_auto_preamp);
    json_kv_num(out, true, "eq_pk", snap.eq_peak_gain_db);
    json_kv_str(out, true, "eq_name", ipc_text(snap.eq_preset, snap.eq_preset_len));

    let bn = clamp(snap.eq_band_count, 0, 32);
    out.append(",\"eq_bands\":[");
    for i in bn {
        if i > 0 { out.push(','); }
        let b = snap.eq_bands[i];
        out.push('{');
        json_kv_bool(out, false, "on", b.enabled);
        json_kv_int(out, true, "ch", b.channel);
        json_kv_int(out, true, "k", b.kind);
        json_kv_num(out, true, "f", b.freq_hz);
        json_kv_num(out, true, "q", b.q);
        json_kv_num(out, true, "g", b.gain_db);
        out.push('}');
    }
    out.push(']');

    json_kv_int(out, true, "q_cnt", snap.queue_count);
    json_kv_int(out, true, "q_idx", snap.queue_idx);
    json_kv_int(out, true, "q_win0", snap.queue_window_start);
    let qn = clamp(snap.queue_window_len, 0, SNAPSHOT_QUEUE_CAP);
    out.append(",\"q_items\":[");
    for i in qn {
        if i > 0 { out.push(','); }
        let it = snap.queue_items[i];
        out.push('{');
        json_kv_str(out, false, "t", ipc_text(it.title, it.title_len));
        json_kv_str(out, true, "u", ipc_text(it.uri, it.uri_len));
        json_kv_int(out, true, "d", it.duration_ms as! i64);
        json_kv_bool(out, true, "s", it.is_stream);
        out.push('}');
    }
    out.push(']');
    if snap.reconnecting { json_kv_bool(out, true, "reconn", true); }
    if snap.last_error_len > 0 { json_kv_str(out, true, "err", ipc_text(snap.last_error, snap.last_error_len)); }
    if snap.recording { json_kv_bool(out, true, "rec", true); }
    if snap.rec_ms > 0 { json_kv_int(out, true, "rec_ms", snap.rec_ms as! i64); }
    if snap.dvr_secs > 0 { json_kv_int(out, true, "dvr_s", snap.dvr_secs); }
    if snap.clip_count > 0 { json_kv_int(out, true, "clips", snap.clip_count); }
    if snap.cued_active { json_kv_bool(out, true, "cued", true); }
    if snap.cued_title_len > 0 { json_kv_str(out, true, "cue_t", ipc_text(snap.cued_title, snap.cued_title_len)); }
    json_kv_int(out, true, "q_rev", snap.queue_rev as! i64);
    json_kv_int(out, true, "pl_rev", snap.playlist_rev as! i64);
    if snap.active_playlist_len > 0 {
        json_kv_str(out, true, "pl", ipc_text(snap.active_playlist, snap.active_playlist_len));
    }
    if snap.bitrate_kbps > 0 { json_kv_int(out, true, "br", snap.bitrate_kbps); }
    if snap.bit_depth > 0 { json_kv_int(out, true, "bd", snap.bit_depth); }
    if snap.ext_active { json_kv_bool(out, true, "ext_active", true); }
    if snap.ext_id_len > 0 { json_kv_str(out, true, "ext_id", ipc_text(snap.ext_id, snap.ext_id_len)); }
    if snap.ext_name_len > 0 { json_kv_str(out, true, "ext_name", ipc_text(snap.ext_name, snap.ext_name_len)); }
    if snap.ext_artist_len > 0 { json_kv_str(out, true, "ext_artist", ipc_text(snap.ext_artist, snap.ext_artist_len)); }
    if snap.ext_album_len > 0 { json_kv_str(out, true, "ext_album", ipc_text(snap.ext_album, snap.ext_album_len)); }
    if snap.ext_attrib_label_len > 0 {
        json_kv_str(out, true, "ext_attrib_label", ipc_text(snap.ext_attrib_label, snap.ext_attrib_label_len));
    }
    if snap.ext_attrib_url_len > 0 {
        json_kv_str(out, true, "ext_attrib_url", ipc_text(snap.ext_attrib_url, snap.ext_attrib_url_len));
    }
    if snap.ext_url_len > 0 { json_kv_str(out, true, "ext_url", ipc_text(snap.ext_url, snap.ext_url_len)); }
    if snap.ext_cover_url_len > 0 {
        json_kv_str(out, true, "ext_cover_url", ipc_text(snap.ext_cover_url, snap.ext_cover_url_len));
    }
    if snap.ext_audio_badge_len > 0 {
        json_kv_str(out, true, "ext_audio_badge", ipc_text(snap.ext_audio_badge, snap.ext_audio_badge_len));
    }
    if snap.ext_device_name_len > 0 {
        json_kv_str(out, true, "ext_device_name", ipc_text(snap.ext_device_name, snap.ext_device_name_len));
    }
    if snap.ext_notice_len > 0 { json_kv_str(out, true, "ext_notice", ipc_text(snap.ext_notice, snap.ext_notice_len)); }
    if snap.ext_route_mode > 0 { json_kv_int(out, true, "ext_route_mode", snap.ext_route_mode); }
    if snap.ext_connected { json_kv_bool(out, true, "ext_connected", true); }
    if snap.ext_logged_in { json_kv_bool(out, true, "ext_logged_in", true); }
    if snap.ext_is_active { json_kv_bool(out, true, "ext_is_active", true); }
    if snap.ext_shuffle { json_kv_bool(out, true, "ext_shuffle", true); }
    if snap.ext_repeat > 0 { json_kv_int(out, true, "ext_repeat", snap.ext_repeat); }
    if snap.ext_volume > 0 { json_kv_int(out, true, "ext_volume", snap.ext_volume); }
    if snap.ext_pos_ms > 0 { json_kv_int(out, true, "ext_pos_ms", snap.ext_pos_ms as! i64); }
    if snap.ext_sync_mono_ms > 0 { json_kv_int(out, true, "ext_sync_mono_ms", snap.ext_sync_mono_ms as! i64); }
    if snap.ext_active || snap.ext_speed != 1.0 { json_kv_num(out, true, "ext_speed", snap.ext_speed); }
    if snap.ext_dur_ms > 0 { json_kv_int(out, true, "ext_dur_ms", snap.ext_dur_ms as! i64); }
    if snap.ext_actions_mask > 0 { json_kv_int(out, true, "ext_actions_mask", snap.ext_actions_mask); }
    if snap.policy_no_dvr { json_kv_bool(out, true, "policy_no_dvr", true); }
    if snap.policy_no_record { json_kv_bool(out, true, "policy_no_record", true); }
    if snap.policy_no_restream { json_kv_bool(out, true, "policy_no_restream", true); }
    if snap.policy_no_crossfade { json_kv_bool(out, true, "policy_no_crossfade", true); }
    if snap.out_dev_id_len > 0 { json_kv_str(out, true, "out_dev_id", ipc_text(snap.out_dev_id, snap.out_dev_id_len)); }
    if snap.out_dev_fallback { json_kv_bool(out, true, "out_dev_fallback", true); }
    if snap.meta_track_num > 0 { json_kv_int(out, true, "meta_track_num", snap.meta_track_num); }
    if snap.meta_genre_len > 0 { json_kv_str(out, true, "meta_genre", ipc_text(snap.meta_genre, snap.meta_genre_len)); }
    if snap.meta_codec_len > 0 { json_kv_str(out, true, "meta_codec", ipc_text(snap.meta_codec, snap.meta_codec_len)); }
    if snap.meta_lufs_db != 0.0 { json_kv_num(out, true, "meta_lufs_db", snap.meta_lufs_db); }
    out.push('}');
    return true;
}

// Serializes `list` to JSON (`{"presets":["..."]}`).
fn presets_to_json(list: const DaemonPresetList&, out: u8[>..]&) {
    out.clear();
    out.append("{\"presets\":[");
    let n = clamp(list.count, 0, 64);
    for i in n {
        if i > 0 { out.push(','); }
        json::format_string(out, ipc_text(list.names[i][..], list.lens[i]));
    }
    out.append("]}");
}

// Encodes full queue items into `DaemonQueueText` JSON (`{"rev":...,"cursor":...,"total":...,"items":[...]}`).
// Excess items that would exceed `QUEUE_TEXT_CAP` (49152 bytes) are omitted safely so JSON stays valid.
fn ipc_encode_queue_text(
    rev:    u64,
    cursor: i64,
    total:  i64,
    items:  const QueueItemRef[:],
    out:    DaemonQueueText&,
) -> bool {
    out = DaemonQueueText { rev: rev, .. };
    var buf: u8[>..] = [];
    buf.push('{');
    json_kv_int(buf, false, "rev", rev as! i64);
    json_kv_int(buf, true, "cursor", cursor);
    json_kv_int(buf, true, "total", total);
    buf.append(",\"items\":[");
    guard buf.len + 2 <= QUEUE_TEXT_CAP else { return false; }

    var item_buf: u8[>..] = [];
    var emitted:  i64     = 0;
    for &it in items {
        item_buf.clear();
        if emitted > 0 { item_buf.push(','); }
        item_buf.push('{');
        json_kv_str(item_buf, false, "uri", it.uri);
        json_kv_str(item_buf, true, "label", it.label);
        json_kv_int(item_buf, true, "duration_ms", it.duration_ms as! i64);
        json_kv_bool(item_buf, true, "is_stream", it.is_stream);
        item_buf.push('}');
        if buf.len + item_buf.len + 2 > QUEUE_TEXT_CAP {
            break;
        }
        buf.append(item_buf[..]);
        emitted += 1;
    }
    buf.append("]}");
    ipc_set_text16(out.data, out.len, buf[..]);
    return true;
}

// Serializes `list` to JSON (`{"rev":...,"active":"...","playlists":["..."]}`).
fn playlists_to_json(list: const DaemonPlaylistList&, out: u8[>..]&) {
    out.clear();
    out.push('{');
    json_kv_int(out, false, "rev", list.rev as! i64);
    json_kv_str(out, true, "active", ipc_text(list.active, list.active_len));
    out.append(",\"playlists\":[");
    let n = clamp(list.count, 0, PLAYLIST_LIST_CAP);
    for i in n {
        if i > 0 { out.push(','); }
        json::format_string(out, ipc_text(list.names[i][..], list.lens[i]));
    }
    out.append("]}");
}

fn wire_read_eq_band(r: json::Reader&) -> EqBandDto {
    var b = EqBandDto { .. };
    json::each_member(r) { key =>
        if key == "on" { b.enabled = json::read_bool(r); }
        else if key == "ch" { b.channel = clamp(json::read_int(r), 0, 2) as! u8; }
        else if key == "k" { b.kind = clamp(json::read_int(r), 0, 7) as! u8; }
        else if key == "f" { b.freq_hz = json::read_number(r); }
        else if key == "q" { b.q = json::read_number(r); }
        else if key == "g" { b.gain_db = json::read_number(r); }
        else { json::skip(r); }
    };
    return b;
}

fn wire_read_q_item(r: json::Reader&, scratch: u8[>..]&) -> QueueEntryView {
    var it = QueueEntryView { .. };
    json::each_member(r) { key =>
        if key == "t" { ipc_set_text8(it.title, it.title_len, json::read_string(r, scratch)); }
        else if key == "u" { ipc_set_text8(it.uri, it.uri_len, json::read_string(r, scratch)); }
        else if key == "d" { it.duration_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "s" { it.is_stream = json::read_bool(r); }
        else { json::skip(r); }
    };
    return it;
}

// Parses a state snapshot JSON payload emitted by `snapshot_to_json`.
fn snapshot_from_json(raw: const u8[:], out: DaemonStateSnapshot&) -> bool {
    out = DaemonStateSnapshot { .. };
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "ver" { out.state_ver = max(0, json::read_int(r)) as! u64; }
        else if key == "playing" { out.playing = json::read_bool(r); }
        else if key == "paused" { out.paused = json::read_bool(r); }
        else if key == "xfade" { out.crossfading = json::read_bool(r); }
        else if key == "xf_a" { out.crossfade_alpha = json::read_number(r) as! f32; }
        else if key == "deck" { out.active_deck = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "pos_ms" { out.position_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "dur_ms" { out.duration_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "seekable" { out.seekable = json::read_bool(r); }
        else if key == "live" { out.is_live = json::read_bool(r); }
        else if key == "vol" { out.volume = json::read_number(r); }
        else if key == "rate" { out.playback_rate = json::read_number(r); }
        else if key == "pitch" { out.pitch_preserve = json::read_bool(r); }
        else if key == "repeat" { out.repeat_mode = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "shuffle" { out.shuffle = json::read_bool(r); }
        else if key == "xf_ms" { out.crossfade_ms = clamp(json::read_int(r), 0, 60000) as! u32; }
        else if key == "xf_curve" { out.crossfade_curve = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "trim" { out.silence_trim = json::read_bool(r); }
        else if key == "trim_db" { out.silence_trim_db = json::read_number(r) as! f32; }
        else if key == "lufs" { out.lufs_norm = json::read_bool(r); }
        else if key == "limiter" { out.limiter_enabled = json::read_bool(r); }
        else if key == "vis_pre" { out.vis_tap_pre_eq = json::read_bool(r); }
        else if key == "gen_on" { out.gen_active = json::read_bool(r); }
        else if key == "gen_k" { out.gen_kind = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "gen_hz" { out.gen_freq_hz = json::read_number(r); }
        else if key == "gen_db" { out.gen_gain_db = json::read_number(r); }
        else if key == "sr" { out.sample_rate = max(0, json::read_int(r)) as! u32; }
        else if key == "ch" { out.channels = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "fmt" { ipc_set_text8(out.format_name, out.format_len, json::read_string(r, scratch)); }
        else if key == "title" { ipc_set_text8(out.title, out.title_len, json::read_string(r, scratch)); }
        else if key == "uri" { ipc_set_text16(out.uri, out.uri_len, json::read_string(r, scratch)); }
        else if key == "icy" { ipc_set_text8(out.icy_title, out.icy_title_len, json::read_string(r, scratch)); }
        else if key == "eq_mode" { out.eq_mode = clamp(json::read_int(r), 0, 3) as! u8; }
        else if key == "eq_byp" { out.eq_bypass = json::read_bool(r); }
        else if key == "eq_pre" { out.eq_preamp_db = json::read_number(r); }
        else if key == "eq_auto" { out.eq_auto_preamp = json::read_bool(r); }
        else if key == "eq_pk" { out.eq_peak_gain_db = json::read_number(r); }
        else if key == "eq_name" { ipc_set_text8(out.eq_preset, out.eq_preset_len, json::read_string(r, scratch)); }
        else if key == "eq_bands" {
            json::each_element(r) {
                let band = wire_read_eq_band(r);
                if out.eq_band_count < 32 {
                    out.eq_bands[out.eq_band_count] = band;
                    out.eq_band_count += 1;
                }
            };
        } else if key == "q_cnt" { out.queue_count = json::read_int(r); }
        else if key == "q_idx" { out.queue_idx = json::read_int(r); }
        else if key == "q_win0" { out.queue_window_start = json::read_int(r); }
        else if key == "q_items" {
            json::each_element(r) {
                let it = wire_read_q_item(r, scratch);
                if out.queue_window_len < SNAPSHOT_QUEUE_CAP {
                    out.queue_items[out.queue_window_len] = it;
                    out.queue_window_len += 1;
                }
            };
        } else if key == "reconn" { out.reconnecting = json::read_bool(r); }
        else if key == "err" { ipc_set_text8(out.last_error, out.last_error_len, json::read_string(r, scratch)); }
        else if key == "rec" { out.recording = json::read_bool(r); }
        else if key == "rec_ms" { out.rec_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "dvr_s" { out.dvr_secs = clamp(json::read_int(r), 0, 65535) as! u16; }
        else if key == "clips" { out.clip_count = clamp(json::read_int(r), 0, 65535) as! u16; }
        else if key == "cued" { out.cued_active = json::read_bool(r); }
        else if key == "cue_t" { ipc_set_text8(out.cued_title, out.cued_title_len, json::read_string(r, scratch)); }
        else if key == "q_rev" { out.queue_rev = max(0, json::read_int(r)) as! u64; }
        else if key == "pl_rev" { out.playlist_rev = max(0, json::read_int(r)) as! u64; }
        else if key == "pl" { ipc_set_text8(out.active_playlist, out.active_playlist_len, json::read_string(r, scratch)); }
        else if key == "br" { out.bitrate_kbps = clamp(json::read_int(r), 0, 0xFFFF_FFFF) as! u32; }
        else if key == "bd" { out.bit_depth = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "ext_active" { out.ext_active = json::read_bool(r); }
        else if key == "ext_id" { ipc_set_text8(out.ext_id, out.ext_id_len, json::read_string(r, scratch)); }
        else if key == "ext_name" { ipc_set_text8(out.ext_name, out.ext_name_len, json::read_string(r, scratch)); }
        else if key == "ext_artist" { ipc_set_text8(out.ext_artist, out.ext_artist_len, json::read_string(r, scratch)); }
        else if key == "ext_album" { ipc_set_text8(out.ext_album, out.ext_album_len, json::read_string(r, scratch)); }
        else if key == "ext_attrib_label" {
            ipc_set_text8(out.ext_attrib_label, out.ext_attrib_label_len, json::read_string(r, scratch));
        } else if key == "ext_attrib_url" {
            ipc_set_text8(out.ext_attrib_url, out.ext_attrib_url_len, json::read_string(r, scratch));
        } else if key == "ext_url" {
            ipc_set_text8(out.ext_url, out.ext_url_len, json::read_string(r, scratch));
        } else if key == "ext_cover_url" {
            ipc_set_text8(out.ext_cover_url, out.ext_cover_url_len, json::read_string(r, scratch));
        } else if key == "ext_audio_badge" {
            ipc_set_text8(out.ext_audio_badge, out.ext_audio_badge_len, json::read_string(r, scratch));
        } else if key == "ext_device_name" {
            ipc_set_text8(out.ext_device_name, out.ext_device_name_len, json::read_string(r, scratch));
        } else if key == "ext_notice" {
            ipc_set_text8(out.ext_notice, out.ext_notice_len, json::read_string(r, scratch));
        } else if key == "ext_route_mode" { out.ext_route_mode = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "ext_connected" { out.ext_connected = json::read_bool(r); }
        else if key == "ext_logged_in" { out.ext_logged_in = json::read_bool(r); }
        else if key == "ext_is_active" { out.ext_is_active = json::read_bool(r); }
        else if key == "ext_shuffle" { out.ext_shuffle = json::read_bool(r); }
        else if key == "ext_repeat" { out.ext_repeat = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "ext_volume" { out.ext_volume = clamp(json::read_int(r), 0, 255) as! u8; }
        else if key == "ext_pos_ms" { out.ext_pos_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "ext_sync_mono_ms" { out.ext_sync_mono_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "ext_speed" { out.ext_speed = json::read_number(r) as! f32; }
        else if key == "ext_dur_ms" { out.ext_dur_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "ext_actions_mask" { out.ext_actions_mask = clamp(json::read_int(r), 0, 65535) as! u16; }
        else if key == "policy_no_dvr" { out.policy_no_dvr = json::read_bool(r); }
        else if key == "policy_no_record" { out.policy_no_record = json::read_bool(r); }
        else if key == "policy_no_restream" { out.policy_no_restream = json::read_bool(r); }
        else if key == "policy_no_crossfade" { out.policy_no_crossfade = json::read_bool(r); }
        else if key == "out_dev_id" {
            ipc_set_text8(out.out_dev_id, out.out_dev_id_len, json::read_string(r, scratch));
        } else if key == "out_dev_fallback" { out.out_dev_fallback = json::read_bool(r); }
        else if key == "meta_track_num" { out.meta_track_num = clamp(json::read_int(r), 0, 65535) as! u16; }
        else if key == "meta_genre" {
            ipc_set_text8(out.meta_genre, out.meta_genre_len, json::read_string(r, scratch));
        } else if key == "meta_codec" {
            ipc_set_text8(out.meta_codec, out.meta_codec_len, json::read_string(r, scratch));
        } else if key == "meta_lufs_db" { out.meta_lufs_db = json::read_number(r) as! f32; }
        else {
            json::skip(r);
        }
    };
    return json::finish(r);
}

fn wire_read_queue_json_item(r: json::Reader&, scratch: u8[>..]&) -> QueueJsonItem {
    var it = QueueJsonItem { .. };
    json::each_member(r) { key =>
        if key == "uri" { ipc_set_text16(it.uri, it.uri_len, json::read_string(r, scratch)); }
        else if key == "label" { ipc_set_text8(it.label, it.label_len, json::read_string(r, scratch)); }
        else if key == "duration_ms" { it.duration_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "is_stream" { it.is_stream = json::read_bool(r); }
        else { json::skip(r); }
    };
    return it;
}

// Parses a full queue JSON payload emitted by `ipc_encode_queue_text` (`GET /api/v1/queue`).
fn queue_json_decode(
    raw:        const u8[:],
    out_rev:    u64&,
    out_cursor: i64&,
    out_total:  i64&,
    out_items:  QueueJsonItem[:],
    out_count:  i64&,
) -> bool {
    out_rev = 0;
    out_cursor = -1;
    out_total = 0;
    out_count = 0;
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "rev" { out_rev = max(0, json::read_int(r)) as! u64; }
        else if key == "cursor" { out_cursor = json::read_int(r); }
        else if key == "total" { out_total = max(0, json::read_int(r)); }
        else if key == "items" {
            json::each_element(r) {
                let it = wire_read_queue_json_item(r, scratch);
                if out_count < out_items.len {
                    out_items[out_count] = it;
                    out_count += 1;
                }
            };
        } else {
            json::skip(r);
        }
    };
    return json::finish(r);
}

// Parses `{"presets":["..."]}` into `out`.
fn presets_from_json(raw: const u8[:], out: DaemonPresetList&) -> bool {
    out = DaemonPresetList { .. };
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "presets" {
            json::each_element(r) {
                let nm = json::read_string(r, scratch);
                if out.count < 64 {
                    var ln: u8 = 0;
                    ipc_set_text8(out.names[out.count][..], ln, nm);
                    out.lens[out.count] = ln;
                    out.count += 1;
                }
            };
        } else {
            json::skip(r);
        }
    };
    return json::finish(r);
}

// Parses `{"rev":...,"active":"...","playlists":["..."]}` into `out`.
fn playlists_from_json(raw: const u8[:], out: DaemonPlaylistList&) -> bool {
    out = DaemonPlaylistList { .. };
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "rev" {
            out.rev = max(0, json::read_int(r)) as! u64;
        } else if key == "active" {
            ipc_set_text8(out.active, out.active_len, json::read_string(r, scratch));
        } else if key == "playlists" {
            json::each_element(r) {
                let nm = json::read_string(r, scratch);
                if out.count < PLAYLIST_LIST_CAP {
                    var ln: u8 = 0;
                    ipc_set_text8(out.names[out.count][..], ln, nm);
                    out.lens[out.count] = ln;
                    out.count += 1;
                }
            };
        } else {
            json::skip(r);
        }
    };
    return json::finish(r);
}
