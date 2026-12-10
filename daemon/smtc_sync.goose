// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// OS media transport (WinRT SMTC / MPRIS2 / Now Playing) sync and command routing.
namespace kometa_daemon;

import std;
import etch from "../../goose-etch";
import smtc from "../../goose-smtc";
import kometa_ipc from "../ipc";

// Tracks last pushed SMTC properties to avoid redundant COM/D-Bus updates each tick.
struct SmtcSyncTracker {
    initialized:     bool    = false,
    last_cover_seq:  u64     = 0,
    last_ext_active: bool    = false,
    last_playing:    bool    = false,
    last_paused:     bool    = false,
    last_shuffle:    bool    = false,
    last_repeat:     u8      = 255,
    last_rate:       f64     = -1.0,
    last_dur_ms:     u64     = 0,
    last_pos_ms:     u64     = 0,
    last_tl_mono_ms: i64     = 0,
    last_title:      u8[128] = [0; 128],
    last_title_len:  u8      = 0,
    last_artist:     u8[96]  = [0; 96],
    last_artist_len: u8      = 0,
    last_album:      u8[96]  = [0; 96],
    last_album_len:  u8      = 0,
}

fn smtc_repeat_for_display(ext_active: bool, raw_repeat: u8) -> smtc::SmtcRepeatMode {
    if ext_active {
        if raw_repeat == kometa_ipc::PLUGIN_REPEAT_TRACK { return smtc::SmtcRepeatMode.Track; }
        if raw_repeat == kometa_ipc::PLUGIN_REPEAT_CONTEXT { return smtc::SmtcRepeatMode.List; }
        return smtc::SmtcRepeatMode.Off;
    }
    if raw_repeat == 1 { return smtc::SmtcRepeatMode.Track; }
    if raw_repeat == 2 { return smtc::SmtcRepeatMode.List; }
    return smtc::SmtcRepeatMode.Off;
}

// Resolves normalized SMTC display metadata and transport state from `eng` (local or `ext_active`).
fn smtc_display_fields(
    eng:         const PlayerEngine&,
    out_title:   u8[>..]&,
    out_artist:  u8[>..]&,
    out_album:   u8[>..]&,
    out_pos_ms:  u64&,
    out_dur_ms:  u64&,
    out_shuffle: bool&,
    out_repeat:  smtc::SmtcRepeatMode&,
    out_rate:    f64&,
) {
    out_title.clear();
    out_artist.clear();
    out_album.clear();
    if eng.ext.active {
        if eng.ext.title_len > 0 {
            out_title.append(eng.ext.title[..eng.ext.title_len]);
        } else {
            out_title.append(eng.ext.name[..eng.ext.name_len]);
        }
        if eng.ext.artist_len > 0 {
            out_artist.append(eng.ext.artist[..eng.ext.artist_len]);
        } else {
            out_artist.append(eng.ext.attrib_label[..eng.ext.attrib_len]);
        }
        out_album.append(eng.ext.album[..eng.ext.album_len]);
        out_pos_ms = sources_effective_pos_ms(eng.ext);
        out_dur_ms = eng.ext.dur_ms;
        out_shuffle = eng.ext.shuffle;
        out_repeat = smtc_repeat_for_display(true, eng.ext.repeat);
        out_rate = if eng.ext.speed > 0.0 && eng.ext.speed <= 4.0 { eng.ext.speed } else { 1.0 };
        return;
    }

    let cur .= engine_cur_deck_ro(eng);
    if eng.gen_active {
        out_title.append("Signal Generator");
    } else if cur.active && cur.feeder.icy_len > 0 {
        out_title.append(cur.feeder.icy_title[..cur.feeder.icy_len]);
    } else if cur.active && etch::title_slice(eng.cur_meta).len > 0 {
        out_title.append(etch::title_slice(eng.cur_meta));
    } else if cur.active && cur.title_len > 0 {
        out_title.append(cur.title[..cur.title_len]);
    }
    if !eng.gen_active && cur.active {
        out_artist.append(etch::artist_slice(eng.cur_meta));
        out_album.append(etch::album_slice(eng.cur_meta));
    }
    out_pos_ms = if cur.active { deck_slot_position_ms(cur) } else { 0 };
    out_dur_ms = if cur.active { cur.duration_ms } else { 0 };
    out_shuffle = eng.cfg.shuffle;
    out_repeat = smtc_repeat_for_display(false, eng.cfg.repeat_mode);
    out_rate = clamp(eng.cfg.playback_rate, 0.25, 4.0);
}

// Translates an OS media transport event into a `DaemonCmd` for local or external source routing.
fn smtc_event_to_cmd(ev: const smtc::SmtcEvent&, ext_active: bool, out_cmd: kometa_ipc::DaemonCmd&) -> bool {
    out_cmd = kometa_ipc::DaemonCmd { .. };
    match ev.kind {
        Button => {
            match ev.button {
                Play => { out_cmd.kind = kometa_ipc::DaemonCmdKind.Play; return true; },
                Pause => { out_cmd.kind = kometa_ipc::DaemonCmdKind.Pause; return true; },
                Stop => { out_cmd.kind = kometa_ipc::DaemonCmdKind.Pause; return true; },
                Next => { out_cmd.kind = kometa_ipc::DaemonCmdKind.Next; return true; },
                ChannelUp => { out_cmd.kind = kometa_ipc::DaemonCmdKind.Next; return true; },
                Previous => { out_cmd.kind = kometa_ipc::DaemonCmdKind.Prev; return true; },
                ChannelDown => { out_cmd.kind = kometa_ipc::DaemonCmdKind.Prev; return true; },
                FastForward => {
                    out_cmd.kind = kometa_ipc::DaemonCmdKind.SeekRelMs;
                    out_cmd.arg_i64 = 10000;
                    return true;
                },
                Rewind => {
                    out_cmd.kind = kometa_ipc::DaemonCmdKind.SeekRelMs;
                    out_cmd.arg_i64 = -10000;
                    return true;
                },
                _ => { return false; },
            }
        },
        SeekMs => {
            out_cmd.kind = kometa_ipc::DaemonCmdKind.SeekAbsMs;
            out_cmd.arg_i64 = ev.position_ms as! i64;
            return true;
        },
        SetRate => {
            guard ev.rate == ev.rate && ev.rate > 0.0 else { return false; }
            out_cmd.kind = kometa_ipc::DaemonCmdKind.SetRate;
            out_cmd.arg_f64 = clamp(ev.rate, 0.25, 4.0);
            return true;
        },
        SetShuffle => {
            out_cmd.kind = kometa_ipc::DaemonCmdKind.SetShuffle;
            out_cmd.arg_bool = ev.enabled;
            return true;
        },
        SetRepeat => {
            out_cmd.kind = kometa_ipc::DaemonCmdKind.SetRepeat;
            out_cmd.arg_u8 = if ext_active {
                match ev.repeat {
                    Track => kometa_ipc::PLUGIN_REPEAT_TRACK,
                    List => kometa_ipc::PLUGIN_REPEAT_CONTEXT,
                    Off => kometa_ipc::PLUGIN_REPEAT_OFF,
                }
            } else {
                match ev.repeat {
                    Track => 1,
                    List => 2,
                    Off => 0,
                }
            };
            return true;
        },
        _ => { return false; },
    }
}

// Pushes changed status, metadata, timeline, transport flags, and artwork to `ctx`.
fn smtc_sync_push(ctx: smtc::SmtcContext&, trk: SmtcSyncTracker&, eng: const PlayerEngine&) {
    guard ctx.is_active() else { return; }
    let first = !trk.initialized;
    if first {
        let _ = ctx.set_media_type(smtc::SmtcMediaType.Music);
        trk.initialized = true;
    }

    var title:  u8[>..]              = [];
    var artist: u8[>..]              = [];
    var album:  u8[>..]              = [];
    var pos_ms: u64                  = 0;
    var dur_ms: u64                  = 0;
    var shuf:   bool                 = false;
    var rep_m:  smtc::SmtcRepeatMode = smtc::SmtcRepeatMode.Off;
    var rate:   f64                  = 1.0;
    smtc_display_fields(eng, title, artist, album, pos_ms, dur_ms, shuf, rep_m, rate);

    var state_or_meta_changed = first;
    if first || eng.playing != trk.last_playing || eng.paused != trk.last_paused {
        let _ = ctx.set_status(eng.playing, eng.paused);
        trk.last_playing = eng.playing;
        trk.last_paused = eng.paused;
        state_or_meta_changed = true;
    }

    let prev_t = kometa_ipc::ipc_text(trk.last_title, trk.last_title_len);
    let prev_a = kometa_ipc::ipc_text(trk.last_artist, trk.last_artist_len);
    let prev_al = kometa_ipc::ipc_text(trk.last_album, trk.last_album_len);
    if first || title[..] != prev_t || artist[..] != prev_a || album[..] != prev_al {
        let _ = ctx.set_metadata(title[..], artist[..], album[..]);
        kometa_ipc::ipc_set_text8(trk.last_title, trk.last_title_len, title[..]);
        kometa_ipc::ipc_set_text8(trk.last_artist, trk.last_artist_len, artist[..]);
        kometa_ipc::ipc_set_text8(trk.last_album, trk.last_album_len, album[..]);
        state_or_meta_changed = true;
    }

    if first || eng.ext.active != trk.last_ext_active || eng.cur_cover_seq != trk.last_cover_seq {
        if eng.ext.active {
            let _ = ctx.set_thumbnail("");
        } else {
            let _ = ctx.set_thumbnail(g_smtc_cover[..]);
        }
        trk.last_ext_active = eng.ext.active;
        trk.last_cover_seq = eng.cur_cover_seq;
    }

    if first || shuf != trk.last_shuffle {
        let _ = ctx.set_shuffle(shuf);
        trk.last_shuffle = shuf;
    }
    let rep_code: u8 = match rep_m { Off => 0, Track => 1, List => 2 };
    if first || rep_code != trk.last_repeat {
        let _ = ctx.set_repeat(rep_m);
        trk.last_repeat = rep_code;
    }
    if first || abs(rate - trk.last_rate) > 0.001 {
        let _ = ctx.set_rate(rate);
        trk.last_rate = rate;
    }

    let now_mono = max(0, clock_ns() / 1_000_000);
    let pos_diff = abs((pos_ms as! i64) - (trk.last_pos_ms as! i64));
    if state_or_meta_changed || dur_ms != trk.last_dur_ms || pos_diff > 1500
        || (eng.playing && !eng.paused && now_mono - trk.last_tl_mono_ms >= 1000)
    {
        let _ = ctx.set_timeline(pos_ms, dur_ms);
        trk.last_pos_ms = pos_ms;
        trk.last_dur_ms = dur_ms;
        trk.last_tl_mono_ms = now_mono;
    }
}

// Drains queued OS SMTC events and applies them onto `eng`.
fn smtc_poll_into_engine(ctx: smtc::SmtcContext&, eng: PlayerEngine&) {
    guard ctx.is_active() else { return; }
    for _ in 16 {
        let ev = ctx.poll_event();
        if ev.is_none() { break; }
        var cmd = kometa_ipc::DaemonCmd { .. };
        if smtc_event_to_cmd(ev, eng.ext.active, cmd) {
            let _ = eng.apply_cmd(cmd);
        }
    }
}
