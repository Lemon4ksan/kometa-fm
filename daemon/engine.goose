// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Dual-deck Equal-Power crossfade playback engine and Master DSP processing chain.
namespace kometa_daemon;

import std;
import os;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import kometa_audio from "../audio";
import kometa_ipc from "../ipc";

const ENGINE_SAMPLE_RATE:        u32 = 48000;
const ENGINE_SINK_BUF_FRAMES:    u32 = 16384;
const ENGINE_SLOT_RING_FRAMES:   u32 = 32768;
const ENGINE_PUMP_MIN_FREE_FR:   i64 = 24576;
const ENGINE_PUMP_STEREO_CHUNK:  i64 = 4096;
const ENGINE_XFADE_RAMP_FR:      i64 = 128;
const ENGINE_LUFS_RAMP_FR:       i64 = 1024;
const ENGINE_PREOPEN_LEAD_MS:    u64 = 350;
const ENGINE_LIMITER_KNEE_START: f32 = 0.96;
const ENGINE_LIMITER_HEADROOM:   f32 = 0.0285;
const ENGINE_SMTC_HEAD_READ_CAP: i64 = 524288;
const ENGINE_SMTC_MAX_PROBE_CAP: i64 = 2097152;
const ENGINE_SMTC_COVER_CAP:     i64 = 1048576;

// Top-level MixerBus, PlaylistQueue, and decode/artwork scratch owners (Goose forbids nested `root struct` fields).
var g_bus:               kometa_audio::MixerBus                        = kometa_audio::MixerBus { .. };
var g_queue:             kometa::PlaylistQueue                         = kometa::PlaylistQueue { .. };
var g_pump_pcm_raw:      f32[kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32];
var g_smtc_probe_buf:    u8[>..]                                       = [];
var g_smtc_cover:        u8[>..]                                       = [];
var g_ext_cover_url:     u8[192]                                       = [0; 192];
var g_ext_cover_url_len: u8                                            = 0;

// One physical playback deck owning decode handles, WSOLA time-stretch, and LUFS metering.
struct DeckSlot {
    feeder:        DeckFeeder                    = DeckFeeder { .. },
    ts:            kometa_dsp::TimeStretchStereo = kometa_dsp::TimeStretchStereo { .. },
    lufs:          kometa_dsp::LufsMeter         = kometa_dsp::LufsMeter { .. },
    slot_handle:   u64                           = 0,
    active:        bool                          = false,
    slot_opened:   bool                          = false,
    queue_idx:     i64                           = -1,
    sample_rate:   u32                           = ENGINE_SAMPLE_RATE,
    channels:      u8                            = 2,
    duration_ms:   u64                           = 0,
    seekable:      bool                          = false,
    is_live:       bool                          = false,
    format_name:   u8[24]                        = [0; 24],
    format_len:    u8                            = 0,
    bitrate_kbps:  u32                           = 0,
    bit_depth:     u8                            = 0,
    meta_dirty:    bool                          = false,
    title:         u8[128]                       = [0; 128],
    title_len:     u8                            = 0,
    uri:           u8[256]                       = [0; 256],
    uri_len:       u16                           = 0,
    lufs_gain:     f32                           = 1.0,
    target_gain:   f32                           = 1.0,
    sil_lead_done: bool                          = false,
    eof_decoded:   bool                          = false,
    eos_marked:    bool                          = false,
    base_pos_ms:   u64                           = 0,
    fed_frames:    u64                           = 0,
    ts_rate:       f64                           = 1.0,
}

inline fn engine_xfade_gains(alpha_in: f64, curve: u8, out_g: f32&, in_g: f32&) {
    let t = clamp(alpha_in, 0.0, 1.0);
    if curve == 1 {
        out_g = (1.0 - t) as f32;
        in_g = t as f32;
        return;
    }
    let half_pi = 1.5707963267948966;
    let s = 0.5 - 0.5 * kometa_dsp::dsp_cos(3.141592653589793 * t);
    let theta = half_pi * s;
    out_g = kometa_dsp::dsp_cos(theta) as f32;
    in_g = kometa_dsp::dsp_sin(theta) as f32;
}

fn engine_format_label(fmt: kometa_codec::AudioFormat) -> const u8[:] {
    return match fmt {
        Wav => "WAV",
        Pcm => "PCM",
        Aiff => "AIFF",
        Flac => "FLAC",
        Alac => "ALAC",
        Mp3 => "MP3",
        OggFlac => "Ogg FLAC",
        OggVorbis => "Vorbis",
        OggOpus => "Opus",
        AacAdts => "AAC",
        Dsd => "DSD",
        Ac3 => "AC-3",
        Eac3 => "E-AC-3",
        WavPack => "WavPack",
        Ape => "APE",
        Mpc => "MPC",
        Wma => "WMA",
        Unknown => "Stream",
    };
}

fn deck_slot_close(slot: DeckSlot&) {
    if slot.slot_handle != 0 {
        let _ = g_bus.slot_close(slot.slot_handle);
        slot.slot_handle = 0;
    }
    feeder_close(slot.feeder);
    feeder_dec(slot.feeder.slot_id).reset();
    slot.active = false;
    slot.slot_opened = false;
    slot.queue_idx = -1;
    slot.eof_decoded = false;
    slot.eos_marked = false;
    slot.sil_lead_done = false;
    slot.base_pos_ms = 0;
    slot.fed_frames = 0;
    slot.ts_rate = 1.0;
    slot.lufs_gain = 1.0;
    slot.target_gain = 1.0;
    slot.bitrate_kbps = 0;
    slot.bit_depth = 0;
    slot.meta_dirty = false;
}

fn deck_calc_kbps(bytes: u64, dur_ms: u64) -> u32 {
    guard bytes > 0 && dur_ms > 0 else { return 0; }
    guard bytes <= 0xFFFF_FFFF_FFFF_FFFF / 8 else { return 0; }
    let kbps = (bytes * 8 + (dur_ms / 2)) / dur_ms;
    return min(kbps, 0xFFFF_FFFF) as! u32;
}

fn deck_adts_kbps(hdr: const kometa_codec::AacAdtsHeader&) -> u32 {
    guard hdr.frame_bytes > 0 && hdr.sample_rate > 0 else { return 0; }
    let spf: u64 = (hdr.samples_per_frame as u64) * (max(1, hdr.num_raw_blocks) as u64);
    guard spf > 0 else { return 0; }
    let denom = spf * 1000;
    let num = (hdr.frame_bytes as u64) * 8 * hdr.sample_rate;
    return min((num + denom / 2) / denom, 0xFFFF_FFFF) as! u32;
}

fn deck_slot_refresh_telemetry(slot: DeckSlot&) {
    let id = slot.feeder.slot_id;
    let dec .= feeder_dec(id);
    let ds .= feeder_ds(id);
    let pipe .= feeder_pipe(id);

    let is_mmap = slot.feeder.kind == FeederKind.Mmap;
    let fmt = if is_mmap { ds.info().format } else { dec.stream_info.format };
    let sr = slot.sample_rate;
    let ch = slot.channels;

    var bd: u8 = 0;
    if fmt == kometa_codec::AudioFormat.Wav
        || fmt == kometa_codec::AudioFormat.Pcm
        || fmt == kometa_codec::AudioFormat.Aiff
        || fmt == kometa_codec::AudioFormat.Alac
        || fmt == kometa_codec::AudioFormat.WavPack
        || fmt == kometa_codec::AudioFormat.Ape
    {
        bd = if is_mmap { ds.info().bits_per_sample } else { dec.stream_info.bits_per_sample };
    } else if fmt == kometa_codec::AudioFormat.Flac {
        bd = if dec.has_flac() && dec.flac_ref().stream_info.bits_per_sample > 0 {
            dec.flac_ref().stream_info.bits_per_sample
        } else if is_mmap {
            ds.info().bits_per_sample
        } else {
            dec.stream_info.bits_per_sample
        };
    } else if fmt == kometa_codec::AudioFormat.OggFlac {
        bd = if dec.has_ogg_flac() && dec.ogg_flac_ref().flac.stream_info.bits_per_sample > 0 {
            dec.ogg_flac_ref().flac.stream_info.bits_per_sample
        } else {
            dec.stream_info.bits_per_sample
        };
    } else if is_mmap && ds.backend == kometa::DeckBackendKind.Webm && ds.webm_info.audio.bit_depth > 0 {
        bd = ds.webm_info.audio.bit_depth;
    } else if !is_mmap && pipe.container == kometa::StreamContainerKind.Webm && pipe.webm_info.audio.bit_depth > 0 {
        bd = pipe.webm_info.audio.bit_depth;
    }

    var br: u32 = 0;
    let raw_ch = if dec.raw_channels > 0 { dec.raw_channels } else { ch };
    if (fmt == kometa_codec::AudioFormat.Wav
        || fmt == kometa_codec::AudioFormat.Pcm
        || fmt == kometa_codec::AudioFormat.Aiff) && sr > 0 && raw_ch > 0 && bd > 0
    {
        br = (((sr as u64) * raw_ch * bd) / 1000) as! u32;
    } else if fmt == kometa_codec::AudioFormat.Mp3 {
        if dec.has_mp3() && dec.mp3_ref().last_header.bitrate_kbps > 0 {
            br = dec.mp3_ref().last_header.bitrate_kbps;
        } else if is_mmap && ds.mp3_hdr.bitrate_kbps > 0 {
            br = ds.mp3_hdr.bitrate_kbps;
        }
    } else if fmt == kometa_codec::AudioFormat.AacAdts {
        if dec.has_aac() && dec.aac_ref().is_adts && dec.aac_ref().last_header.frame_bytes > 0 {
            br = deck_adts_kbps(dec.aac_ref().last_header);
        } else if is_mmap && ds.backend == kometa::DeckBackendKind.AacAdts {
            br = deck_adts_kbps(ds.aac_hdr);
        }
    }

    if br == 0 {
        if is_mmap && ds.backend == kometa::DeckBackendKind.Mp4 {
            let b_bps = if ds.mp4_info.audio.avg_bitrate > 0 { ds.mp4_info.audio.avg_bitrate } else { ds.mp4_info.audio.max_bitrate };
            br = b_bps / 1000;
        } else if !is_mmap && pipe.container == kometa::StreamContainerKind.Mp4 {
            let b_bps = if pipe.mp4_info.audio.avg_bitrate > 0 { pipe.mp4_info.audio.avg_bitrate } else { pipe.mp4_info.audio.max_bitrate };
            br = b_bps / 1000;
        }
    }

    if br == 0 {
        if is_mmap {
            let ab: u64 = if ds.audio_data_end > ds.audio_data_start {
                (ds.audio_data_end - ds.audio_data_start) as! u64
            } else if ds.file_size > 0 {
                ds.file_size as! u64
            } else {
                0
            };
            br = deck_calc_kbps(ab, slot.duration_ms);
        } else {
            let pos_ms = dec.position_ms();
            if pos_ms >= 250 {
                let raw_consumed = dec.rebased_bytes + dec.src_pos - dec.data_start_pos;
                let stream_bytes: u64 = if raw_consumed > 0 {
                    raw_consumed as! u64
                } else {
                    pipe.fed_bytes
                };
                br = deck_calc_kbps(stream_bytes, pos_ms);
            }
        }
    }

    slot.bit_depth = bd;
    if br > 0 {
        slot.bitrate_kbps = br;
    }
}

fn deck_slot_ensure_mixer(slot: DeckSlot&, cfg: const DaemonConfig&, playing: bool) -> bool {
    if slot.slot_opened { return true; }
    let id = slot.feeder.slot_id;
    let dec .= feeder_dec(id);
    let ds .= feeder_ds(id);

    var sr:  u32 = ENGINE_SAMPLE_RATE;
    var ch:  u8  = 2;
    var dur: i64 = 0;
    var seek_ok = false;
    var fmt = kometa_codec::AudioFormat.Unknown;
    var live = false;

    if slot.feeder.kind == FeederKind.Mmap {
        let info = ds.info();
        guard info.sample_rate >= 8000 else { return false; }
        sr = info.sample_rate;
        ch = max(1, info.channels as i64) as! u8;
        dur = info.duration_ms as! i64;
        seek_ok = info.seekable;
        fmt = info.format;
    } else {
        guard dec.ready && dec.stream_info.sample_rate >= 8000 else { return false; }
        sr = dec.stream_info.sample_rate;
        ch = max(1, dec.stream_info.channels as i64) as! u8;
        dur = if dec.stream_info.sample_rate > 0 && dec.stream_info.total_frames > 0 {
            ((dec.stream_info.total_frames as! i64) * 1000) / dec.stream_info.sample_rate
        } else {
            0
        };
        seek_ok = false;
        fmt = dec.stream_info.format;
        live = true;
    }

    let dur_u64 = max(0, dur) as! u64;
    slot.sample_rate = sr;
    slot.channels = ch;
    slot.duration_ms = dur_u64;
    slot.seekable = seek_ok;
    slot.is_live = live;
    kometa_ipc::ipc_set_text8(slot.format_name, slot.format_len, engine_format_label(fmt));

    if !live && dur > 0 && slot.queue_idx >= 0 && slot.queue_idx < g_queue.len {
        let item_idx = g_queue.order[slot.queue_idx];
        if item_idx >= 0 && item_idx < g_queue.len && g_queue.items[item_idx].duration_ms == 0 {
            g_queue.items[item_idx].duration_ms = dur_u64;
            slot.meta_dirty = true;
        }
    }
    deck_slot_refresh_telemetry(slot);

    let ts_rate = if cfg.pitch_preserve { cfg.playback_rate } else { 1.0 };
    slot.ts_rate = ts_rate;
    let _ = slot.ts.init(sr, ts_rate);
    let meter, ok_lufs = kometa_dsp::lufs_init(sr, kometa_dsp::LUFS_DEFAULT_TARGET);
    if ok_lufs { slot.lufs = meter; }
    slot.lufs_gain = 1.0;

    let rate = if cfg.pitch_preserve { 1.0 } else { cfg.playback_rate };
    let h = g_bus.slot_open(kometa_audio::MixerSlotConfig {
        sample_rate:   sr,
        channels:      2,
        ring_frames:   ENGINE_SLOT_RING_FRAMES,
        volume:        slot.target_gain,
        muted:         false,
        playback_rate: rate,
        playing:       playing,
    });
    guard h != 0 else { return false; }
    slot.slot_handle = h;
    slot.slot_opened = true;
    return true;
}

fn deck_slot_open(
    slot:      DeckSlot&,
    slot_id:   u8,
    item:      const kometa::PlaylistItem&,
    queue_idx: i64,
    cfg:       const DaemonConfig&,
    playing:   bool,
    init_gain: f32,
) -> bool {
    slot.feeder.slot_id = slot_id;
    deck_slot_close(slot);
    let uri = item.uri[..];
    let title = if item.title.len > 0 { item.title[..] } else { uri };
    kometa_ipc::ipc_set_text8(slot.title, slot.title_len, title);
    kometa_ipc::ipc_set_text16(slot.uri, slot.uri_len, uri);
    slot.queue_idx = queue_idx;
    slot.target_gain = init_gain;
    guard feeder_open_uri(slot.feeder, uri) else { return false; }
    slot.active = true;

    if slot.feeder.kind == FeederKind.Mmap {
        let st = feeder_pump_mmap_read(slot.feeder);
        if st != kometa::DeckSourceStatus.Error {
            let _ = deck_slot_ensure_mixer(slot, cfg, playing);
        }
    }
    return true;
}

fn deck_to_stereo(src: const f32[:], ch: u8, frames: i64, out_stereo: f32[:]) -> i64 {
    guard frames > 0 && frames * 2 <= out_stereo.len else { return 0; }
    if ch == 1 {
        for f in frames {
            let s = src[f];
            out_stereo[f * 2] = s;
            out_stereo[f * 2 + 1] = s;
        }
        return frames;
    }
    let ch_i = ch as i64;
    for f in frames {
        out_stereo[f * 2] = src[f * ch_i];
        out_stereo[f * 2 + 1] = src[f * ch_i + 1];
    }
    return frames;
}

fn deck_is_below_thresh(stereo: const f32[:], frames: i64, thresh_lin: f32) -> bool {
    for i in (frames * 2) {
        let a = if stereo[i] < 0.0 { -stereo[i] } else { stereo[i] };
        if a > thresh_lin { return false; }
    }
    return true;
}

enum DeckPumpRole {
    Standby,
    Crossfade,
    ActiveMain,
}

inline fn deck_lufs_target_gain(rd: kometa_dsp::LufsReading) -> f32 {
    let cur_lufs = if rd.short_term_lufs > -65.0 { rd.short_term_lufs } else { rd.momentary_lufs };
    if cur_lufs <= -65.0 { return -1.0; }
    let db_corr = clamp(kometa_dsp::LUFS_DEFAULT_TARGET - cur_lufs, -12.0, 8.0);
    return clamp(kometa_dsp::dsp_db_to_lin(db_corr), 0.25, 2.5) as f32;
}

inline fn deck_sync_active_gain(slot: DeckSlot&, want_gain: f32, ramp_fr: i64) {
    slot.target_gain = want_gain;
    if slot.slot_opened {
        let _ = g_bus.slot_set_gain(slot.slot_handle, want_gain, false, ramp_fr);
    }
}

fn deck_slot_pump(slot: DeckSlot&, cfg: const DaemonConfig&, role: DeckPumpRole) {
    guard slot.active && !slot.eof_decoded else { return; }
    let playing = role != DeckPumpRole.Standby;
    let dec .= feeder_dec(slot.feeder.slot_id);
    let ds .= feeder_ds(slot.feeder.slot_id);
    var pcm_st: f32[ENGINE_PUMP_STEREO_CHUNK * 2] = [0.0; ENGINE_PUMP_STEREO_CHUNK * 2];
    var pcm_ts: f32[ENGINE_PUMP_STEREO_CHUNK * 4] = [0.0; ENGINE_PUMP_STEREO_CHUNK * 4];
    let trim_lin: f32 = kometa_dsp::dsp_db_to_lin(cfg.silence_trim_db) as f32;

    for _ in 8 {
        if slot.slot_opened && g_bus.slot_available_write(slot.slot_handle) < ENGINE_PUMP_MIN_FREE_FR {
            break;
        }
        let is_low_lat_pcm = slot.feeder.kind == FeederKind.Mmap
            && ds.ready
            && (ds.track_info.format == kometa_codec::AudioFormat.Wav
                || ds.track_info.format == kometa_codec::AudioFormat.Pcm
                || ds.track_info.format == kometa_codec::AudioFormat.Aiff
                || ds.track_info.format == kometa_codec::AudioFormat.Dsd);
        let slot_ch = max(1, slot.channels as i64);
        let raw_cap = if is_low_lat_pcm {
            min(kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32, ENGINE_PUMP_STEREO_CHUNK * slot_ch)
        } else {
            kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32
        };
        let res, st = feeder_decode_step(slot.feeder, g_pump_pcm_raw[..raw_cap]);
        if st == kometa::DeckSourceStatus.Eos || st == kometa::DeckSourceStatus.Error {
            slot.eof_decoded = true;
            if slot.slot_opened && !slot.eos_marked {
                let _ = g_bus.slot_mark_eos(slot.slot_handle);
                slot.eos_marked = true;
            }
            break;
        }
        if !slot.slot_opened {
            if !deck_slot_ensure_mixer(slot, cfg, playing) {
                if st != kometa::DeckSourceStatus.PcmFrame { break; }
            }
        } else {
            deck_slot_refresh_telemetry(slot);
        }
        if st != kometa::DeckSourceStatus.PcmFrame || res.frames_written <= 0 {
            if st == kometa::DeckSourceStatus.NeedRead { break; }
            if !res.err.ok() && res.err != kometa_codec::CodecError.NeedMoreInput {
                feeder_set_err(slot.feeder, "Decode output buffer error");
                slot.eof_decoded = true;
                if slot.slot_opened && !slot.eos_marked {
                    let _ = g_bus.slot_mark_eos(slot.slot_handle);
                    slot.eos_marked = true;
                }
                break;
            }
            continue;
        }

        let src_ch = if dec.downmix_stereo && slot.channels > 2 { 2 } else { slot.channels };
        let src_ch_i = max(1, src_ch as i64);
        var done_fr: i64 = 0;
        while done_fr < res.frames_written {
            let chunk_fr = min(ENGINE_PUMP_STEREO_CHUNK, res.frames_written - done_fr);
            let s0 = done_fr * src_ch_i;
            let s1 = (done_fr + chunk_fr) * src_ch_i;
            done_fr += chunk_fr;
            guard s1 <= kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32 else { break; }
            let fr = deck_to_stereo(g_pump_pcm_raw[s0..s1], src_ch, chunk_fr, pcm_st[..]);
            guard fr > 0 else { continue; }

            if cfg.silence_trim && !slot.sil_lead_done {
                if deck_is_below_thresh(pcm_st[..], fr, trim_lin) {
                    slot.base_pos_ms += ((fr * 1000) / max(1, slot.sample_rate as! i64)) as! u64;
                    continue;
                }
                slot.sil_lead_done = true;
            }

            let rd = slot.lufs.feed_stereo(pcm_st[..(fr * 2)]);
            if cfg.lufs_norm {
                let tgt = deck_lufs_target_gain(rd);
                if tgt > 0.0 {
                    slot.lufs_gain = slot.lufs_gain * 0.90 + tgt * 0.10;
                }
            } else {
                slot.lufs_gain = 1.0;
            }
            if role == DeckPumpRole.ActiveMain && slot.slot_opened {
                let want_gain = if cfg.lufs_norm { slot.lufs_gain } else { 1.0 };
                let diff = want_gain - slot.target_gain;
                if diff > 0.002 || diff < -0.002 || (want_gain == 1.0 && slot.target_gain != 1.0) {
                    deck_sync_active_gain(slot, want_gain, ENGINE_LUFS_RAMP_FR);
                }
            }

            if cfg.pitch_preserve && cfg.playback_rate != 1.0 {
                let _ = slot.ts.set_rate(cfg.playback_rate);
                var in_off: i64 = 0;
                while in_off < fr {
                    let c, w = slot.ts.process_stereo(pcm_st[(in_off * 2)..(fr * 2)], pcm_ts[..]);
                    if w > 0 && slot.slot_opened {
                        let _ = g_bus.slot_write_f32(slot.slot_handle, pcm_ts[..(w * 2)]);
                    }
                    if c > 0 {
                        slot.fed_frames += c as! u64;
                    }
                    if c <= 0 && w <= 0 { break; }
                    in_off += c;
                }
            } else if slot.slot_opened {
                let pushed = g_bus.slot_write_f32(slot.slot_handle, pcm_st[..(fr * 2)]);
                slot.fed_frames += pushed as! u64;
            }
        }
    }
}

fn deck_slot_position_ms(slot: const DeckSlot&) -> u64 {
    guard slot.active && slot.sample_rate > 0 else { return 0; }
    let queued = if slot.slot_opened { g_bus.slot_queued_frames(slot.slot_handle) } else { 0 };
    let queued_src = (queued * slot.ts_rate + 0.5) as! u64;
    let played = if slot.fed_frames > queued_src { slot.fed_frames - queued_src } else { 0 };
    return slot.base_pos_ms + (played * 1000) / slot.sample_rate;
}

// Complete headless audio daemon state orchestrating dual decks, DSP rack, visualizer, and sink.
struct PlayerEngine {
    deck_a:              DeckSlot                       = DeckSlot { .. },
    deck_b:              DeckSlot                       = DeckSlot { .. },
    sink:                kometa_audio::AudioSink        = kometa_audio::AudioSink { .. },
    eq:                  kometa_dsp::EqualizerRack      = kometa_dsp::EqualizerRack { .. },
    limiter:             kometa_dsp::CompressorStereo   = kometa_dsp::CompressorStereo { .. },
    vis:                 kometa_dsp::VisualizerEngine   = kometa_dsp::VisualizerEngine { .. },
    gen:                 kometa_dsp::SignalGenerator    = kometa_dsp::SignalGenerator { .. },
    cfg:                 DaemonConfig                   = DaemonConfig { .. },
    data_dir:            u8[512]                        = [0; 512],
    data_dir_len:        u16                            = 0,
    active_deck:         u8                             = 0,
    crossfading:         bool                           = false,
    xfade_elapsed_ms:    f64                            = 0.0,
    xfade_dur_ms:        f64                            = 0.0,
    next_preopened:      bool                           = false,
    playing:             bool                           = false,
    paused:              bool                           = false,
    gen_active:          bool                           = false,
    gen_kind:            u8                             = 0,
    gen_freq_hz:         f64                            = 1000.0,
    gen_gain_db:         f64                            = -12.0,
    state_ver:           u64                            = 1,
    queue_rev:           u64                            = 0,
    playlist_rev:        u64                            = 0,
    pub_queue_rev:       u64                            = 0,
    pub_playlist_rev:    u64                            = 0,
    active_playlist:     u8[48]                         = [0; 48],
    active_playlist_len: u8                             = 0,
    vis_seq:             u64                            = 0,
    last_vis:            kometa_dsp::VisualizerSnapshot = kometa_dsp::VisualizerSnapshot { .. },
    last_error:          u8[96]                         = [0; 96],
    last_error_len:      u8                             = 0,
    last_reconnecting:   bool                           = false,
    pos_persist_acc_ms:  i64                            = 0,
    dvr:                 DvrRecorder                    = DvrRecorder { .. },
    deck_b_cued:         bool                           = false,
    limiter_active:      bool                           = false,
    initialized:         bool                           = false,
    ext:                 ExtSourceRuntime               = ExtSourceRuntime { .. },
    audio_backend:       kometa_audio::AudioBackend     = kometa_audio::AudioBackend.Auto,
    out_dev_id:          u8[128]                        = [0; 128],
    out_dev_id_len:      u8                             = 0,
    out_dev_fallback:    bool                           = false,
    hub_port:            u16                            = 0,
    plugin_token:        u8[64]                         = [0; 64],
    plugin_token_len:    u8                             = 0,
    sources_rev:         u64                            = 0,
    pub_sources_rev:     u64                            = 0,
    audio_devs_rev:      u64                            = 0,
    pub_audio_devs_rev:  u64                            = 0,
    cur_meta:            etch::TagMeta                  = etch::TagMeta { .. },
    cur_meta_uri:        u8[512]                        = [0; 512],
    cur_meta_uri_len:    u16                            = 0,
    cur_cover_seq:       u64                            = 0,
}

fn engine_probe_queue_item(item_idx: i64) {
    guard item_idx >= 0 && item_idx < g_queue.len else { return; }
    if g_queue.items[item_idx].is_stream { return; }
    if g_queue.items[item_idx].duration_ms > 0 && g_queue.items[item_idx].title.len > 0 { return; }
    var dur_ms: i64       = 0;
    var title:  u8[..256] = [];
    if ingest_probe_local_info(g_queue.items[item_idx].uri[..], dur_ms, title) {
        g_queue.set_item_meta(item_idx, title[..], max(0, dur_ms) as! u64);
    }
}

fn engine_capture_pos(eng: PlayerEngine&) {
    let cur .= engine_cur_deck(eng);
    if cur.active {
        eng.cfg.current_pos_ms = deck_slot_position_ms(cur);
    }
}

fn engine_open_output_sink(eng: PlayerEngine&, req_dev_id: const u8[:]) -> bool {
    let out_cfg = kometa_audio::AudioOutputConfig {
        sample_rate:   ENGINE_SAMPLE_RATE,
        channels:      2,
        buffer_frames: ENGINE_SINK_BUF_FRAMES,
        backend:       eng.audio_backend,
        ..
    };
    let ok = if req_dev_id.len > 0 {
        eng.sink.open_device(out_cfg, req_dev_id)
    } else {
        eng.sink.open(out_cfg)
    };
    guard ok else { return false; }
    kometa_ipc::ipc_set_text8(eng.out_dev_id, eng.out_dev_id_len, eng.sink.resolved_device_id_str());
    eng.out_dev_fallback = eng.sink.used_fallback();
    return true;
}

fn engine_probe_local_tags(eng: PlayerEngine&, uri: const u8[:]) {
    let cur_u = kometa_ipc::ipc_text(eng.cur_meta_uri, eng.cur_meta_uri_len);
    if uri == cur_u { return; }

    eng.cur_meta = etch::TagMeta { .. };
    g_ext_cover_url_len = 0;
    g_smtc_cover.clear();
    kometa_ipc::ipc_set_text16(eng.cur_meta_uri, eng.cur_meta_uri_len, uri);
    eng.cur_cover_seq += 1;
    guard uri.len > 0 else { return; }

    let mf, ok_m = kometa_ipc::file_open(uri);
    guard ok_m && mf.size > 0 else { return; }
    defer kometa_ipc::file_close(mf);

    let fsz = mf.size as! i64;
    var head_cap = min(fsz, ENGINE_SMTC_HEAD_READ_CAP);
    g_smtc_probe_buf.resize(head_cap, 0);
    let n_rd, ok_rd = kometa_ipc::file_read(mf, 0, g_smtc_probe_buf[..head_cap]);
    guard ok_rd && n_rd > 0 else {
        g_smtc_probe_buf.clear();
        return;
    }

    var ps = etch::ProbeSession { .. };
    var bag = etch::TagBag { .. };
    var cov_tmp: u8[..ENGINE_SMTC_COVER_CAP] = [];
    ps.begin(fsz);
    var req, st = ps.feed_head(g_smtc_probe_buf[..n_rd], bag, eng.cur_meta, cov_tmp);
    if st == etch::Status.NeedMore && fsz > head_cap {
        head_cap = min(fsz, ENGINE_SMTC_MAX_PROBE_CAP);
        g_smtc_probe_buf.resize(head_cap, 0);
        let n_big, ok_big = kometa_ipc::file_read(mf, 0, g_smtc_probe_buf[..head_cap]);
        if ok_big && n_big > 0 {
            ps.begin(fsz);
            cov_tmp.clear();
            req, st = ps.feed_head(g_smtc_probe_buf[..n_big], bag, eng.cur_meta, cov_tmp);
        }
    }
    if st == etch::Status.NeedRange && req.valid && req.length > 0 && req.length <= ENGINE_SMTC_MAX_PROBE_CAP {
        g_smtc_probe_buf.resize(req.length, 0);
        let n_tail, ok_tail = kometa_ipc::file_read(mf, req.offset as! u64, g_smtc_probe_buf[..req.length]);
        if ok_tail && n_tail > 0 {
            let _ = ps.feed_range(g_smtc_probe_buf[..n_tail], bag, eng.cur_meta, cov_tmp);
        }
    }
    if cov_tmp.len > 0 && cov_tmp.len <= ENGINE_SMTC_COVER_CAP {
        g_smtc_cover.append(cov_tmp[..]);
    }
    g_smtc_probe_buf.clear();
}

// Initializes persistence, MixerBus, AudioSink, EqualizerRack, Limiter, and VisualizerEngine.
fn init(
    eng:      PlayerEngine&,
    data_dir: const u8[:],
    backend:  kometa_audio::AudioBackend = kometa_audio::AudioBackend.Auto,
) -> bool {
    dvr_reset(eng.dvr);
    eng.ext = ExtSourceRuntime { .. };
    g_ext_queue = kometa_ipc::PluginQueueMsg { .. };
    g_ext_cover_url_len = 0;
    g_smtc_cover.clear();
    eng.cur_cover_seq += 1;
    eng.cur_meta = etch::TagMeta { .. };
    eng.cur_meta_uri_len = 0;
    g_smtc_cover.clear();
    eng.audio_backend = backend;
    eng.deck_b_cued = false;
    eng.deck_a.feeder.slot_id = 0;
    eng.deck_b.feeder.slot_id = 1;
    guard storage_load_all(data_dir, eng.cfg, eng.eq, g_queue) else { return false; }
    kometa_ipc::ipc_set_text16(eng.data_dir, eng.data_dir_len, data_dir);
    sources_discover_all(data_dir);

    g_bus.close();
    let bus_ok = g_bus.init(kometa_audio::MixerBusConfig {
        sample_rate:         ENGINE_SAMPLE_RATE,
        max_slots:           4,
        default_ring_frames: ENGINE_SLOT_RING_FRAMES,
        master_gain:         clamp(eng.cfg.volume, 0.0, 2.0) as f32,
        clip_mode:           kometa_audio::BusClipMode.HardClamp,
    });
    guard bus_ok else { return false; }

    let req_dev = kometa_ipc::ipc_text(eng.cfg.output_device_id, eng.cfg.output_device_id_len);
    guard engine_open_output_sink(eng, req_dev) else {
        g_bus.close();
        return false;
    }

    let comp, ok_comp = kometa_dsp::compressor_init(kometa_dsp::CompressorConfig {
        sample_rate:  ENGINE_SAMPLE_RATE,
        threshold_db: -0.5,
        knee_db:      2.0,
        ratio:        20.0,
        attack_s:     0.0005,
        release_s:    0.08,
    });
    guard ok_comp else { return false; }
    eng.limiter = comp;

    let vis_ok = eng.vis.set_config(kometa_dsp::VisualizerConfig {
        band_count:     64,
        scope_len:      64,
        goniometer_len: 32,
        ..
    });
    guard vis_ok else { return false; }

    let q_rep = if eng.cfg.repeat_mode == 1 {
        kometa::RepeatMode.One
    } else if eng.cfg.repeat_mode == 2 {
        kometa::RepeatMode.All
    } else {
        kometa::RepeatMode.Off
    };
    g_queue.set_repeat(q_rep);
    g_queue.set_shuffle(eng.cfg.shuffle, 0x9E37_79B9_7F4A_7C15);
    for i in min(g_queue.len, 16) {
        engine_probe_queue_item(i);
    }
    kometa_ipc::ipc_set_text8(
        eng.active_playlist,
        eng.active_playlist_len,
        eng.cfg.active_playlist[..eng.cfg.active_playlist_len],
    );
    eng.queue_rev = 1;
    eng.playlist_rev = 1;
    eng.sources_rev = 1;
    eng.audio_devs_rev = 1;
    eng.pub_queue_rev = 0;
    eng.pub_playlist_rev = 0;
    eng.pub_sources_rev = 0;
    eng.pub_audio_devs_rev = 0;
    eng.initialized = true;
    if g_queue.len > 0 && eng.cfg.current_idx >= 0 && eng.cfg.current_idx < g_queue.len {
        let b_idx = g_queue.order[eng.cfg.current_idx];
        if b_idx >= 0 && b_idx < g_queue.len && !g_queue.items[b_idx].is_stream {
            let resume_ms = eng.cfg.current_pos_ms;
            if engine_open_at_index(eng, eng.cfg.current_idx, false) {
                if resume_ms > 0 {
                    let _ = engine_seek_active_ms(eng, resume_ms);
                }
                eng.playing = true;
                eng.paused = true;
                eng.state_ver += 1;
            }
        }
    }
    return true;
}

// Closes decks, external sources, mixer bus, and audio sink, flushing final state to disk.
fn shutdown(eng: PlayerEngine&) {
    guard eng.initialized else { return; }
    engine_deactivate_source(eng);
    if eng.dvr.recording {
        let _ = dvr_stop_rec(eng.dvr);
    }
    engine_capture_pos(eng);
    deck_slot_close(eng.deck_a);
    deck_slot_close(eng.deck_b);
    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
    if ddir.len > 0 {
        let _ = storage_save_state(ddir, eng.cfg);
        let _ = storage_save_eq(ddir, eng.eq);
        let _ = storage_save_queue(ddir, g_queue);
    }
    eng.sink.close();
    g_bus.close();
    g_smtc_cover.clear();
    eng.initialized = false;
}

// Applies Equalizer APO `.txt` lines onto `eng.eq` and persists if `data_dir` is set.
fn apply_apo_text(eng: PlayerEngine&, txt: const u8[:], reset_first: bool) -> bool {
    let prev_bypass = eng.eq.bypass;
    guard eng.eq.parse_apo_config(txt) else { return false; }
    if !reset_first {
        eng.eq.set_bypass(prev_bypass);
    }
    eng.cfg.eq_mode = engine_eq_mode_to_u8(eng.eq.mode);
    eng.cfg.active_preset_len = 0;
    engine_apply_auto_preamp(eng);
    engine_persist_eq_and_state(eng);
    eng.state_ver += 1;
    return true;
}

inline fn engine_cur_deck_ro(eng: const PlayerEngine&) -> const DeckSlot& {
    if eng.active_deck == 0 { return eng.deck_a; }
    return eng.deck_b;
}

inline fn engine_cur_deck(eng: PlayerEngine&) -> DeckSlot& {
    if eng.active_deck == 0 { return eng.deck_a; }
    return eng.deck_b;
}

inline fn engine_alt_deck(eng: PlayerEngine&) -> DeckSlot& {
    if eng.active_deck == 0 { return eng.deck_b; }
    return eng.deck_a;
}

fn engine_finish_crossfade(eng: PlayerEngine&) {
    guard eng.crossfading else { return; }
    let out_slot .= engine_cur_deck(eng);
    let in_slot .= engine_alt_deck(eng);
    deck_slot_close(out_slot);
    eng.active_deck = if eng.active_deck == 0 { 1 } else { 0 };
    eng.crossfading = false;
    eng.xfade_elapsed_ms = 0.0;
    eng.xfade_dur_ms = 0.0;
    eng.next_preopened = false;
    eng.deck_b_cued = false;
    eng.cfg.current_idx = in_slot.queue_idx;
    let want_g = if eng.cfg.lufs_norm { in_slot.lufs_gain } else { 1.0 };
    in_slot.lufs_gain = want_g;
    deck_sync_active_gain(in_slot, want_g, ENGINE_XFADE_RAMP_FR);
    if in_slot.feeder.kind == FeederKind.Mmap {
        engine_probe_local_tags(eng, in_slot.uri[..in_slot.uri_len]);
    } else {
        engine_probe_local_tags(eng, "");
    }
    eng.state_ver += 1;
}

fn engine_finish_gapless(eng: PlayerEngine&) {
    let out_slot .= engine_cur_deck(eng);
    let in_slot .= engine_alt_deck(eng);
    guard in_slot.active else { return; }
    deck_slot_close(out_slot);
    eng.active_deck = if eng.active_deck == 0 { 1 } else { 0 };
    eng.crossfading = false;
    eng.xfade_elapsed_ms = 0.0;
    eng.xfade_dur_ms = 0.0;
    eng.next_preopened = false;
    eng.deck_b_cued = false;
    eng.cfg.current_idx = in_slot.queue_idx;
    eng.cfg.current_pos_ms = 0;
    let want_g = if eng.cfg.lufs_norm { in_slot.lufs_gain } else { 1.0 };
    in_slot.lufs_gain = want_g;
    in_slot.target_gain = want_g;
    if !in_slot.slot_opened {
        let _ = deck_slot_ensure_mixer(in_slot, eng.cfg, true);
    }
    if in_slot.slot_opened {
        let _ = g_bus.slot_set_gain(in_slot.slot_handle, want_g, false, 0);
        let _ = g_bus.slot_play(in_slot.slot_handle);
    }
    if in_slot.feeder.kind == FeederKind.Mmap {
        engine_probe_local_tags(eng, in_slot.uri[..in_slot.uri_len]);
    } else {
        engine_probe_local_tags(eng, "");
    }
    eng.state_ver += 1;
}

fn engine_open_at_index(eng: PlayerEngine&, q_idx: i64, start_playing: bool) -> bool {
    let prev_cursor = g_queue.cursor;
    guard g_queue.select(q_idx) else { return false; }
    let item, ok_it = g_queue.current();
    guard ok_it else { return false; }
    eng.crossfading = false;
    eng.xfade_elapsed_ms = 0.0;
    eng.next_preopened = false;
    eng.deck_b_cued = false;
    deck_slot_close(eng.deck_b);
    eng.active_deck = 0;
    let ok = deck_slot_open(eng.deck_a, 0, item, q_idx, eng.cfg, start_playing, 1.0);
    if ok {
        if eng.deck_a.feeder.kind == FeederKind.Mmap {
            engine_probe_local_tags(eng, item.uri[..]);
        } else {
            engine_probe_local_tags(eng, "");
        }
        eng.playing = start_playing;
        eng.paused = !start_playing;
        if start_playing && eng.sink.is_open { let _ = eng.sink.resume(); }
        eng.cfg.current_idx = q_idx;
        eng.cfg.current_pos_ms = 0;
        eng.gen_active = false;
        if g_queue.cursor != prev_cursor || eng.deck_a.meta_dirty {
            eng.deck_a.meta_dirty = false;
            eng.queue_rev += 1;
        }
        if eng.deck_a.feeder.stream_err && eng.deck_a.feeder.last_err_len > 0 {
            kometa_ipc::ipc_set_text8(
                eng.last_error,
                eng.last_error_len,
                eng.deck_a.feeder.last_err[..eng.deck_a.feeder.last_err_len],
            );
        } else {
            eng.last_error_len = 0;
        }
        eng.last_reconnecting = false;
    } else {
        eng.playing = false;
        eng.paused = false;
        let err_s = if eng.deck_a.feeder.last_err_len > 0 {
            eng.deck_a.feeder.last_err[..eng.deck_a.feeder.last_err_len]
        } else {
            "Failed to open media"
        };
        kometa_ipc::ipc_set_text8(eng.last_error, eng.last_error_len, err_s);
        eng.last_reconnecting = false;
    }
    eng.state_ver += 1;
    return ok;
}

fn engine_sync_deck_rate(slot: DeckSlot&, cfg: const DaemonConfig&) {
    guard slot.active else { return; }
    if cfg.pitch_preserve {
        slot.ts_rate = cfg.playback_rate;
        let _ = slot.ts.set_rate(cfg.playback_rate);
        if slot.slot_opened { let _ = g_bus.slot_set_playback_rate(slot.slot_handle, 1.0); }
    } else {
        slot.ts_rate = 1.0;
        let _ = slot.ts.set_rate(1.0);
        if slot.slot_opened { let _ = g_bus.slot_set_playback_rate(slot.slot_handle, cfg.playback_rate); }
    }
}

fn engine_sync_rates(eng: PlayerEngine&) {
    engine_sync_deck_rate(eng.deck_a, eng.cfg);
    engine_sync_deck_rate(eng.deck_b, eng.cfg);
}

fn engine_step_playback_flags(eng: PlayerEngine&, dt_ms: i64) {
    let cur .= engine_cur_deck(eng);
    let alt .= engine_alt_deck(eng);
    let alt_id: u8 = if eng.active_deck == 0 { 1 } else { 0 };

    if eng.playing && !eng.paused && !eng.crossfading && cur.active {
        if !eng.next_preopened && !eng.deck_b_cued && cur.duration_ms > 0 && (g_queue.len > 1 || eng.cfg.repeat_mode == 1) {
            let pos = deck_slot_position_ms(cur);
            let rem = if cur.duration_ms > pos { cur.duration_ms - pos } else { 0 };
            let eff_xf = min(eng.cfg.crossfade_ms as u64, cur.duration_ms / 2);
            let lead = if eff_xf > 0 { eff_xf + ENGINE_PREOPEN_LEAD_MS } else { ENGINE_PREOPEN_LEAD_MS };
            if rem <= lead {
                let saved_idx = g_queue.cursor;
                let nxt, has_nxt = g_queue.advance_next(true);
                let nxt_idx = g_queue.cursor;
                let _ = g_queue.select(saved_idx);
                if has_nxt {
                    let init_gain: f32 = if eff_xf == 0 { 1.0 } else { 0.0 };
                    if deck_slot_open(alt, alt_id, nxt, nxt_idx, eng.cfg, false, init_gain) {
                        eng.next_preopened = true;
                    }
                }
            }
        }

        var should_start_xf = false;
        if eng.next_preopened && alt.active && cur.duration_ms > 0 {
            let pos = deck_slot_position_ms(cur);
            let rem = if cur.duration_ms > pos { cur.duration_ms - pos } else { 0 };
            let eff_xf = min(eng.cfg.crossfade_ms as u64, cur.duration_ms / 2);
            if eff_xf > 0 && rem <= eff_xf {
                should_start_xf = true;
                eng.xfade_dur_ms = eff_xf;
            }
        }

        if should_start_xf {
            let _, _ = g_queue.advance_next(true);
            eng.crossfading = true;
            eng.xfade_elapsed_ms = 0.0;
            if !alt.slot_opened {
                let _ = deck_slot_ensure_mixer(alt, eng.cfg, true);
            }
            if alt.slot_opened {
                let _ = g_bus.slot_set_gain(alt.slot_handle, 0.0, false, 0);
                let _ = g_bus.slot_play(alt.slot_handle);
            }
            eng.state_ver += 1;
        }
    }

    if eng.crossfading {
        eng.xfade_elapsed_ms += max(0, dt_ms);
        let denom = max(1.0, eng.xfade_dur_ms);
        let alpha = clamp(eng.xfade_elapsed_ms / denom, 0.0, 1.0);
        var g_out: f32 = 1.0;
        var g_in:  f32 = 0.0;
        engine_xfade_gains(alpha, eng.cfg.crossfade_curve, g_out, g_in);
        if cur.slot_opened {
            let _ = g_bus.slot_set_gain(cur.slot_handle, g_out * cur.lufs_gain, false, ENGINE_XFADE_RAMP_FR);
        }
        if alt.slot_opened {
            let _ = g_bus.slot_set_gain(alt.slot_handle, g_in * alt.lufs_gain, false, ENGINE_XFADE_RAMP_FR);
        }
        let cur_done = cur.eof_decoded && (!cur.slot_opened || g_bus.slot_queued_frames(cur.slot_handle) == 0);
        if alpha >= 1.0 || cur_done {
            engine_finish_crossfade(eng);
        }
    } else if eng.playing && !eng.paused && cur.active {
        let cur_done = cur.eof_decoded && (!cur.slot_opened || g_bus.slot_queued_frames(cur.slot_handle) == 0);
        if cur_done {
            if eng.next_preopened && alt.active && eng.cfg.crossfade_ms == 0 {
                let _, _ = g_queue.advance_next(true);
                engine_finish_gapless(eng);
            } else {
                let nxt, has_nxt = g_queue.advance_next(true);
                if has_nxt {
                    let _ = nxt;
                    let _ = engine_open_at_index(eng, g_queue.cursor, true);
                } else {
                    eng.playing = false;
                    eng.paused = false;
                    eng.state_ver += 1;
                }
            }
        }
    }
}

inline fn engine_soft_ceil_sample(x: f32, hit: bool&) -> f32 {
    if !kometa_dsp::dsp_is_finite_f32(x) { return 0.0; }
    let ax = if x < 0.0 { -x } else { x };
    if ax <= ENGINE_LIMITER_KNEE_START { return x; }
    let excess = ax - ENGINE_LIMITER_KNEE_START;
    let mag = ENGINE_LIMITER_KNEE_START + ENGINE_LIMITER_HEADROOM * (excess / (excess + ENGINE_LIMITER_HEADROOM));
    hit = true;
    return if x < 0.0 { -mag } else { mag };
}

fn engine_mix_write_chunk(eng: PlayerEngine&, max_fr: i64) -> i64 {
    guard max_fr > 0 && max_fr <= 2048 else { return 0; }
    var mix_buf: f32[4096] = [0.0; 4096];
    var mixed:   i64       = 0;
    if eng.gen_active {
        eng.gen.fill_stereo(mix_buf[..(max_fr * 2)]);
        mixed = max_fr;
    } else {
        mixed = g_bus.render_mix(mix_buf[..(max_fr * 2)]);
    }
    guard mixed > 0 else { return 0; }
    let view = mix_buf[..(mixed * 2)];
    if eng.cfg.vis_tap_pre_eq {
        eng.vis.feed_stereo(view, ENGINE_SAMPLE_RATE);
    }
    eng.eq.process_stereo(view);
    if eng.cfg.limiter_enabled {
        eng.limiter.process_stereo(view);
        var ceil_hit = false;
        for i in view.len {
            view[i] = engine_soft_ceil_sample(view[i], ceil_hit);
        }
        eng.limiter_active = (eng.limiter.reduction() < -0.1) || ceil_hit;
    } else {
        eng.limiter_active = false;
    }
    if !eng.cfg.vis_tap_pre_eq {
        eng.vis.feed_stereo(view, ENGINE_SAMPLE_RATE);
    }
    let wrote = eng.sink.write_f32(view);
    let allow_dvr = !eng.ext.active || eng.ext.policy.allow_dvr;
    if wrote > 0 && allow_dvr && dvr_push_stereo(eng.dvr, view[..(wrote * 2)]) {
        eng.state_ver += 1;
    }
    return wrote;
}

fn engine_zero_dvr_for_external(eng: PlayerEngine&) {
    if eng.dvr.recording {
        let _ = dvr_stop_rec(eng.dvr);
    }
    for i in g_dvr_pcm.len {
        g_dvr_pcm[i] = 0;
    }
    dvr_reset(eng.dvr);
}

fn engine_close_ext_capture(eng: PlayerEngine&) {
    if eng.ext.slot_handle != 0 {
        let _ = g_bus.slot_close(eng.ext.slot_handle);
        eng.ext.slot_handle = 0;
    }
    if eng.ext.cap.is_open {
        eng.ext.cap.close();
    }
    eng.ext.drift_rate = 1.0;
}

fn engine_setup_ext_capture(eng: PlayerEngine&) {
    engine_close_ext_capture(eng);
    var vc_reason: u8[..128] = [];
    let cap_dev = kometa_ipc::ipc_text(eng.ext.cap_dev_id, eng.ext.cap_dev_len);
    if cap_dev.len > 0 {
        if eng.ext.cap.open_endpoint(cap_dev) {
            let h = g_bus.slot_open(kometa_audio::MixerSlotConfig {
                sample_rate:   ENGINE_SAMPLE_RATE,
                channels:      2,
                ring_frames:   ENGINE_SLOT_RING_FRAMES,
                volume:        1.0,
                muted:         false,
                playback_rate: 1.0,
                playing:       !eng.paused,
                live_input:    true,
            });
            if h != 0 {
                eng.ext.slot_handle = h;
                eng.ext.route_mode = kometa_ipc::EXT_ROUTE_VIRTUAL_CABLE;
                eng.ext.drift_rate = 1.0;
                eng.ext.notice_len = 0;
                return;
            }
            eng.ext.cap.close();
            vc_reason.append("Live mixer slot unavailable");
        } else if eng.ext.cap.status == kometa_audio::CaptureStatus.FeedbackBlocked {
            vc_reason.append("Virtual cable blocked (feedback loop)");
        } else {
            vc_reason.append("Virtual cable unavailable");
        }
    }

    if eng.ext.target_pid > 0 && eng.ext.target_pid <= 0xFFFF_FFFF {
        if eng.ext.cap.open_process_loopback(eng.ext.target_pid as! u32) {
            eng.ext.route_mode = kometa_ipc::EXT_ROUTE_PROCESS_LOOPBACK;
            if vc_reason.len > 0 {
                vc_reason.append("; using Process Loopback (vis only)");
                kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, vc_reason[..]);
            }
            return;
        }
        if vc_reason.len == 0 {
            if eng.ext.cap.is_unsupported() {
                vc_reason.append("Process loopback unavailable on this OS");
            } else {
                vc_reason.append("Process loopback unavailable");
            }
        }
    }

    eng.ext.route_mode = kometa_ipc::EXT_ROUTE_CONTROL_ONLY;
    if vc_reason.len > 0 {
        vc_reason.append("; control-only mode");
        kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, vc_reason[..]);
    } else if eng.ext.notice_len == 0 {
        kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, "Control-only mode (no audio capture)");
    }
}

fn engine_pump_ext_capture(eng: PlayerEngine&) {
    guard eng.ext.active && eng.ext.cap.is_open else { return; }
    if eng.ext.route_mode == kometa_ipc::EXT_ROUTE_VIRTUAL_CABLE && eng.ext.slot_handle != 0 {
        if eng.paused {
            let _ = g_bus.slot_pause(eng.ext.slot_handle);
            for _ in 4 {
                let rd_fr = eng.ext.cap.read_f32(g_ext_cap_pcm[..]);
                if rd_fr <= 0 { break; }
            }
            return;
        }
        let _ = g_bus.slot_play(eng.ext.slot_handle);
        for _ in 4 {
            let free_fr = g_bus.slot_available_write(eng.ext.slot_handle);
            if free_fr < 64 { break; }
            let want_fr = min(free_fr, 2048);
            let rd_fr = eng.ext.cap.read_f32(g_ext_cap_pcm[..(want_fr * 2)]);
            if rd_fr <= 0 { break; }
            let _ = g_bus.slot_write_f32(eng.ext.slot_handle, g_ext_cap_pcm[..(rd_fr * 2)]);
        }
        let q_fr = g_bus.slot_queued_frames(eng.ext.slot_handle);
        let err_fr = (q_fr - EXT_LIVE_CUSHION_FR) as f64;
        let tgt_rate = clamp(1.0 + err_fr * EXT_DRIFT_GAIN, EXT_DRIFT_MIN, EXT_DRIFT_MAX);
        eng.ext.drift_rate = clamp(eng.ext.drift_rate * 0.9 + tgt_rate * 0.1, EXT_DRIFT_MIN, EXT_DRIFT_MAX);
        let _ = g_bus.slot_set_playback_rate(eng.ext.slot_handle, eng.ext.drift_rate);
    } else if eng.ext.route_mode == kometa_ipc::EXT_ROUTE_PROCESS_LOOPBACK {
        for _ in 4 {
            let rd_fr = eng.ext.cap.read_f32(g_ext_cap_pcm[..]);
            if rd_fr <= 0 { break; }
            if eng.ext.status == kometa_ipc::PLUGIN_STATUS_PLAYING && eng.ext.volume > 0 {
                let sc_cnt = rd_fr * 2;
                if eng.ext.volume < 100 {
                    let gain = (eng.ext.volume as f32) / 100.0;
                    for i in sc_cnt {
                        g_ext_cap_pcm[i] *= gain;
                    }
                }
                eng.vis.feed_stereo(g_ext_cap_pcm[..sc_cnt], ENGINE_SAMPLE_RATE);
            }
        }
    }
}

fn engine_deactivate_source(eng: PlayerEngine&) {
    guard eng.ext.active || eng.ext.proc_handle != 0 || eng.ext.cap.is_open || eng.ext.slot_handle != 0 else { return; }
    if eng.ext.id_len > 0 {
        var sd_js: u8[>..] = [];
        if kometa_ipc::host_shutdown_to_json("source_deactivated", sd_js) {
            let _ = sources_queue_outbound_json(kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len), sd_js[..], true);
        }
    }
    engine_close_ext_capture(eng);
    if eng.ext.proc_handle != 0 {
        kometa_ipc::proc_terminate(eng.ext.proc_handle);
        eng.ext.proc_handle = 0;
    }
    eng.ext = ExtSourceRuntime { .. };
    g_ext_queue = kometa_ipc::PluginQueueMsg { .. };
    g_ext_cover_url_len = 0;
    g_smtc_cover.clear();
    eng.cur_cover_seq += 1;
    eng.playing = false;
    eng.paused = false;
    eng.sources_rev += 1;
    eng.queue_rev += 1;
    eng.state_ver += 1;
}

fn engine_activate_source(eng: PlayerEngine&, id: const u8[:]) -> bool {
    let idx = sources_find_manifest_idx(id);
    guard idx >= 0 else { return false; }
    let mf .= g_plugins[idx];
    guard mf.status == kometa_ipc::SourcePluginStatus.Ready else { return false; }

    engine_deactivate_source(eng);
    deck_slot_close(eng.deck_a);
    deck_slot_close(eng.deck_b);
    eng.crossfading = false;
    eng.xfade_elapsed_ms = 0.0;
    eng.xfade_dur_ms = 0.0;
    eng.next_preopened = false;
    eng.deck_b_cued = false;
    eng.gen_active = false;
    eng.playing = false;
    eng.paused = false;
    eng.last_error_len = 0;
    if eng.sink.is_open { eng.sink.flush(); }

    engine_zero_dvr_for_external(eng);

    eng.ext = ExtSourceRuntime {
        active:     true,
        route_mode: kometa_ipc::EXT_ROUTE_CONTROL_ONLY,
        policy:     mf.policy,
        volume:     100,
        speed:      1.0,
        drift_rate: 1.0,
        ..
    };
    kometa_ipc::ipc_set_text8(eng.ext.id, eng.ext.id_len, kometa_ipc::ipc_text(mf.id, mf.id_len));
    kometa_ipc::ipc_set_text8(eng.ext.name, eng.ext.name_len, kometa_ipc::ipc_text(mf.name, mf.name_len));
    kometa_ipc::ipc_set_text8(
        eng.ext.attrib_label,
        eng.ext.attrib_len,
        kometa_ipc::ipc_text(mf.attribution_label, mf.attribution_label_len),
    );
    kometa_ipc::ipc_set_text8(
        eng.ext.attrib_url,
        eng.ext.attrib_url_len,
        kometa_ipc::ipc_text(mf.attribution_url, mf.attribution_url_len),
    );
    let saved_cap = sources_saved_capture_device(idx);
    kometa_ipc::ipc_set_text8(eng.ext.cap_dev_id, eng.ext.cap_dev_len, saved_cap);

    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
    if eng.hub_port > 0 && eng.plugin_token_len > 0 {
        var pdir: u8[..1024] = [];
        guard storage_plugin_data_dir(ddir, id, pdir) else {
            eng.ext = ExtSourceRuntime { .. };
            return false;
        }
        var env_nul: u8[>..] = [];
        guard kometa_ipc::proc_build_plugin_env(
            eng.hub_port,
            kometa_ipc::ipc_text(eng.plugin_token, eng.plugin_token_len),
            pdir[..],
            env_nul,
        ) else {
            eng.ext = ExtSourceRuntime { .. };
            return false;
        }
        let h = kometa_ipc::proc_spawn_supervised(
            kometa_ipc::ipc_text(mf.entry_path, mf.entry_path_len),
            "",
            env_nul[..],
            pdir[..],
        );
        guard h != 0 else {
            eng.ext = ExtSourceRuntime { .. };
            kometa_ipc::ipc_set_text8(eng.last_error, eng.last_error_len, "Failed to spawn source plugin");
            eng.state_ver += 1;
            return false;
        }
        eng.ext.proc_handle = h;
    } else if saved_cap.len > 0 {
        engine_setup_ext_capture(eng);
    }

    eng.sources_rev += 1;
    eng.queue_rev += 1;
    eng.state_ver += 1;
    return true;
}

// Handles an incoming `plugin_hello` message on the main thread.
fn engine_handle_plugin_hello(eng: PlayerEngine&, hello: const kometa_ipc::PluginHelloMsg&) {
    guard eng.ext.active else { return; }
    let hid = kometa_ipc::ipc_text(hello.id, hello.id_len);
    guard hid == kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len) else { return; }

    eng.ext.connected = true;
    eng.ext.target_pid = hello.target_pid;
    if hello.capture_dev_len > 0 {
        kometa_ipc::ipc_set_text8(
            eng.ext.cap_dev_id,
            eng.ext.cap_dev_len,
            kometa_ipc::ipc_text(hello.capture_device_id, hello.capture_dev_len),
        );
    }
    if hello.audio_badge_len > 0 {
        kometa_ipc::ipc_set_text8(
            eng.ext.audio_badge,
            eng.ext.audio_badge_len,
            kometa_ipc::ipc_text(hello.audio_badge, hello.audio_badge_len),
        );
    }
    if hello.has_policy {
        eng.ext.policy.allow_dvr = eng.ext.policy.allow_dvr && hello.allow_dvr;
        eng.ext.policy.allow_record = eng.ext.policy.allow_record && hello.allow_record;
        eng.ext.policy.allow_restream = eng.ext.policy.allow_restream && hello.allow_restream;
        eng.ext.policy.allow_crossfade = eng.ext.policy.allow_crossfade && hello.allow_crossfade;
        eng.ext.policy.require_attribution = eng.ext.policy.require_attribution || hello.require_attrib;
    }
    if !eng.ext.policy.allow_dvr || !eng.ext.policy.allow_record {
        engine_zero_dvr_for_external(eng);
    }

    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
    let out_dev = kometa_ipc::ipc_text(eng.out_dev_id, eng.out_dev_id_len);
    let _ = sources_send_host_config(ddir, out_dev, hid);
    let _ = sources_send_host_cmd(eng.ext, kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.Activate, .. });
    engine_setup_ext_capture(eng);
    eng.state_ver += 1;
}

// Handles an incoming `plugin_state` update on the main thread.
fn engine_handle_plugin_state(eng: PlayerEngine&, st: const kometa_ipc::PluginStateMsg&) {
    guard eng.ext.active else { return; }
    let sid = kometa_ipc::ipc_text(st.id, st.id_len);
    guard sid.len == 0 || sid == kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len) else { return; }

    eng.ext.connected = st.connected;
    eng.ext.logged_in = st.logged_in;
    eng.ext.is_active = st.is_active;
    eng.ext.status = st.status;
    kometa_ipc::ipc_set_text8(eng.ext.device_name, eng.ext.device_name_len, kometa_ipc::ipc_text(st.device_name, st.device_name_len));
    kometa_ipc::ipc_set_text8(eng.ext.title, eng.ext.title_len, kometa_ipc::ipc_text(st.title, st.title_len));
    kometa_ipc::ipc_set_text8(eng.ext.artist, eng.ext.artist_len, kometa_ipc::ipc_text(st.artist, st.artist_len));
    kometa_ipc::ipc_set_text8(eng.ext.album, eng.ext.album_len, kometa_ipc::ipc_text(st.album, st.album_len));
    kometa_ipc::ipc_set_text8(eng.ext.url, eng.ext.url_len, kometa_ipc::ipc_text(st.external_url, st.external_url_len));
    let new_cov_url = kometa_ipc::ipc_text(st.cover_url, st.cover_url_len);
    kometa_ipc::ipc_set_text8(eng.ext.cover_url, eng.ext.cover_url_len, new_cov_url);
    let prev_cov_url = kometa_ipc::ipc_text(g_ext_cover_url, g_ext_cover_url_len);
    if new_cov_url != prev_cov_url {
        kometa_ipc::ipc_set_text8(g_ext_cover_url, g_ext_cover_url_len, new_cov_url);
        g_smtc_cover.clear();
        eng.cur_cover_seq += 1;
        if new_cov_url.len > 0 {
            let _ = ingest_fetch_ext_cover(new_cov_url, ENGINE_SMTC_COVER_CAP, g_smtc_cover);
        }
    }
    kometa_ipc::ipc_set_text8(eng.ext.audio_badge, eng.ext.audio_badge_len, kometa_ipc::ipc_text(st.audio_badge, st.audio_badge_len));
    if st.notice_len > 0 {
        kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, kometa_ipc::ipc_text(st.notice, st.notice_len));
    }
    eng.ext.dur_ms = st.duration_ms;
    eng.ext.pos_ms = st.position_ms;
    let now_mono = max(0, clock_ns() / 1_000_000) as! u64;
    eng.ext.sync_mono_ms = if st.recv_mono_ms > 0 { st.recv_mono_ms } else { now_mono };
    eng.ext.speed = if st.speed > 0.0 && st.speed <= 4.0 { st.speed } else { 1.0 };
    eng.ext.volume = clamp(st.volume as i64, 0, 100) as! u8;
    eng.ext.shuffle = st.shuffle;
    eng.ext.repeat = clamp(st.repeat as i64, 0, 2) as! u8;
    eng.ext.actions_mask = st.available_actions;

    if st.status == kometa_ipc::PLUGIN_STATUS_PLAYING || st.status == kometa_ipc::PLUGIN_STATUS_BUFFERING {
        eng.playing = true;
        eng.paused = false;
    } else if st.status == kometa_ipc::PLUGIN_STATUS_PAUSED {
        eng.playing = true;
        eng.paused = true;
    } else {
        eng.playing = false;
        eng.paused = false;
    }
    if eng.ext.route_mode == kometa_ipc::EXT_ROUTE_VIRTUAL_CABLE && eng.sink.is_open {
        if eng.paused { let _ = eng.sink.pause(); }
        else if eng.playing { let _ = eng.sink.resume(); }
    }
    eng.state_ver += 1;
}

// Handles an incoming `plugin_queue` snapshot on the main thread without overwriting local `g_queue`.
fn engine_handle_plugin_queue(eng: PlayerEngine&, pq: const kometa_ipc::PluginQueueMsg&) {
    guard eng.ext.active else { return; }
    let qid = kometa_ipc::ipc_text(pq.id, pq.id_len);
    guard qid.len == 0 || qid == kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len) else { return; }
    g_ext_queue = pq;
    eng.queue_rev += 1;
    eng.state_ver += 1;
}

// Handles an incoming `plugin_error` notice on the main thread.
fn engine_handle_plugin_error(eng: PlayerEngine&, pe: const kometa_ipc::PluginErrorMsg&) {
    guard eng.ext.active else { return; }
    let pid = kometa_ipc::ipc_text(pe.id, pe.id_len);
    guard pid.len == 0 || pid == kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len) else { return; }
    let msg = kometa_ipc::ipc_text(pe.message, pe.message_len);
    let url = kometa_ipc::ipc_text(pe.action_url, pe.action_url_len);
    if msg.len > 0 {
        kometa_ipc::ipc_set_text8(eng.last_error, eng.last_error_len, msg);
        if url.len > 0 {
            kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, str(msg, " (", url, ")")[..]);
        } else {
            kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, msg);
        }
    }
    eng.state_ver += 1;
}

// Handles source plugin WebSocket disconnect or unexpected exit on the main thread.
fn engine_handle_plugin_disconnect(eng: PlayerEngine&, pd: const kometa_ipc::PluginDisconnectMsg&) {
    guard eng.ext.active else { return; }
    let pid = kometa_ipc::ipc_text(pd.id, pd.id_len);
    guard pid.len == 0 || pid == kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len) else { return; }
    eng.ext.connected = false;
    eng.playing = false;
    eng.paused = false;
    engine_close_ext_capture(eng);
    eng.ext.route_mode = kometa_ipc::EXT_ROUTE_CONTROL_ONLY;
    let rsn = kometa_ipc::ipc_text(pd.reason, pd.reason_len);
    if rsn.len > 0 {
        kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, rsn);
    }
    eng.state_ver += 1;
}

// Validates and saves write-only source config (preserving masked secrets), returning synchronous ACK.
fn engine_handle_source_config_save(
    eng: PlayerEngine&,
    msg: const kometa_ipc::DaemonSourceConfigSaveMsg&,
) -> kometa_ipc::DaemonSourceConfigAck {
    let id = kometa_ipc::ipc_text(msg.id, msg.id_len);
    var ack = kometa_ipc::DaemonSourceConfigAck { req_id: msg.req_id, .. };
    kometa_ipc::ipc_set_text8(ack.id, ack.id_len, id);

    let idx = sources_find_manifest_idx(id);
    guard idx >= 0 else {
        ack.ok = false;
        ack.status = 404;
        kometa_ipc::ipc_set_text8(ack.message, ack.msg_len, "unknown source plugin");
        return ack;
    }

    var err_msg: u8[>..] = [];
    guard sources_apply_config_json_to_saved(
        g_plugins[idx],
        kometa_ipc::ipc_text(msg.json, msg.len),
        g_plugin_cfgs[idx],
        err_msg,
    ) else {
        ack.ok = false;
        ack.status = 400;
        kometa_ipc::ipc_set_text8(ack.message, ack.msg_len, err_msg[..]);
        return ack;
    }

    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
    if ddir.len > 0 {
        guard sources_write_saved_config(ddir, g_plugins[idx], g_plugin_cfgs[idx]) else {
            ack.ok = false;
            ack.status = 500;
            kometa_ipc::ipc_set_text8(ack.message, ack.msg_len, "failed to persist plugin config");
            return ack;
        }
    }

    eng.sources_rev += 1;
    eng.state_ver += 1;
    if eng.ext.active && kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len) == id {
        let out_dev = kometa_ipc::ipc_text(eng.out_dev_id, eng.out_dev_id_len);
        let _ = sources_send_host_config(ddir, out_dev, id);
        let next_cap = sources_saved_capture_device(idx);
        let cur_cap = kometa_ipc::ipc_text(eng.ext.cap_dev_id, eng.ext.cap_dev_len);
        if next_cap != cur_cap {
            kometa_ipc::ipc_set_text8(eng.ext.cap_dev_id, eng.ext.cap_dev_len, next_cap);
            engine_setup_ext_capture(eng);
        }
    }

    ack.ok = true;
    ack.status = 200;
    kometa_ipc::ipc_set_text8(ack.message, ack.msg_len, "saved");
    return ack;
}

inline fn engine_deck_pump_role(eng: const PlayerEngine&, slot_id: u8) -> DeckPumpRole {
    if !eng.playing || eng.paused {
        return DeckPumpRole.Standby;
    }
    if eng.crossfading {
        return DeckPumpRole.Crossfade;
    }
    if eng.active_deck == slot_id {
        return DeckPumpRole.ActiveMain;
    }
    return DeckPumpRole.Standby;
}

// Pumps ingest/decode, Dual-Deck crossfade, DSP chain, Visualizer, and AudioSink for `dt_ms`.
fn step_tick(eng: PlayerEngine&, dt_ms: i64, out_changed: bool&) -> i64 {
    out_changed = false;
    guard eng.initialized else { return 0; }
    let prev_ver = eng.state_ver;
    let prev_cursor = g_queue.cursor;
    let act_before .= engine_cur_deck(eng);
    let prev_opened = act_before.slot_opened;
    let prev_br = act_before.bitrate_kbps;
    let prev_bd = act_before.bit_depth;

    deck_slot_pump(eng.deck_a, eng.cfg, engine_deck_pump_role(eng, 0));
    deck_slot_pump(eng.deck_b, eng.cfg, engine_deck_pump_role(eng, 1));
    engine_step_playback_flags(eng, dt_ms);

    if eng.ext.active {
        if eng.ext.proc_handle != 0 {
            let _ = kometa_ipc::proc_drain_log(eng.ext.proc_handle);
            var exit_code: i32 = 0;
            if kometa_ipc::proc_poll_exit(eng.ext.proc_handle, exit_code) {
                kometa_ipc::proc_terminate(eng.ext.proc_handle);
                eng.ext.proc_handle = 0;
                eng.ext.connected = false;
                eng.playing = false;
                eng.paused = false;
                engine_close_ext_capture(eng);
                eng.ext.route_mode = kometa_ipc::EXT_ROUTE_CONTROL_ONLY;
                if exit_code == 10 {
                    kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, "Plugin binary expired (exit 10)");
                } else {
                    kometa_ipc::ipc_set_text8(eng.ext.notice, eng.ext.notice_len, "Source plugin exited");
                }
                eng.state_ver += 1;
            }
        }
        engine_pump_ext_capture(eng);
    }

    if eng.deck_a.meta_dirty || eng.deck_b.meta_dirty {
        eng.deck_a.meta_dirty = false;
        eng.deck_b.meta_dirty = false;
        eng.queue_rev += 1;
        eng.state_ver += 1;
    } else if g_queue.cursor != prev_cursor {
        eng.queue_rev += 1;
    }

    let act .= engine_cur_deck(eng);
    if (!prev_opened && act.slot_opened)
        || (prev_br == 0 && act.bitrate_kbps > 0)
        || (prev_bd == 0 && act.bit_depth > 0)
    {
        eng.state_ver += 1;
    }
    if act.feeder.reconnecting != eng.last_reconnecting {
        eng.last_reconnecting = act.feeder.reconnecting;
        if act.feeder.reconnecting && act.feeder.last_err_len > 0 {
            kometa_ipc::ipc_set_text8(eng.last_error, eng.last_error_len, act.feeder.last_err[..act.feeder.last_err_len]);
        } else if !act.feeder.reconnecting && act.feeder.last_err_len == 0 {
            eng.last_error_len = 0;
        }
        eng.state_ver += 1;
    } else if act.eof_decoded && act.feeder.last_err_len > 0 && eng.last_error_len == 0 {
        kometa_ipc::ipc_set_text8(eng.last_error, eng.last_error_len, act.feeder.last_err[..act.feeder.last_err_len]);
        eng.state_ver += 1;
    }

    if !eng.playing || eng.paused {
        eng.limiter_active = false;
    }
    let ext_has_audio = eng.ext.active && eng.ext.route_mode == kometa_ipc::EXT_ROUTE_VIRTUAL_CABLE;
    let ext_queued = ext_has_audio && eng.ext.slot_handle != 0 && g_bus.slot_queued_frames(eng.ext.slot_handle) > 0;
    let should_mix_out = (!eng.ext.active || ext_has_audio) && ((eng.playing && !eng.paused) || (ext_queued && !eng.paused));

    var total_out: i64 = 0;
    if eng.sink.active_backend == kometa_audio::AudioBackend.Null {
        let want_fr = clamp((ENGINE_SAMPLE_RATE * max(1, dt_ms)) / 1000, 128, 2048);
        let sink_free = eng.sink.available_write();
        let max_fr = min(want_fr, sink_free);
        if max_fr > 0 && should_mix_out {
            total_out = engine_mix_write_chunk(eng, max_fr);
        } else {
            let _ = eng.sink.drain_pending(0);
        }
    } else if should_mix_out {
        // Keep the OS audio ring topped up against the hardware clock rather than throttling to `dt_ms`.
        var passes: i64 = 0;
        while passes < 8 && should_mix_out {
            passes += 1;
            let sink_free = eng.sink.available_write();
            let max_fr = min(sink_free, 2048);
            guard max_fr >= 256 || (passes == 1 && max_fr > 0) else { break; }
            if passes > 1 && !eng.gen_active {
                if eng.ext.active {
                    engine_pump_ext_capture(eng);
                } else {
                    deck_slot_pump(eng.deck_a, eng.cfg, engine_deck_pump_role(eng, 0));
                    deck_slot_pump(eng.deck_b, eng.cfg, engine_deck_pump_role(eng, 1));
                }
            }
            let wrote = engine_mix_write_chunk(eng, max_fr);
            total_out += wrote;
            if wrote < max_fr { break; }
        }
    }

    eng.vis.step(max(0, dt_ms), eng.last_vis);
    eng.vis_seq += 1;
    if eng.playing && !eng.paused {
        eng.pos_persist_acc_ms += max(0, dt_ms);
        if eng.pos_persist_acc_ms >= 30000 {
            eng.pos_persist_acc_ms = 0;
            engine_capture_pos(eng);
            let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
            if ddir.len > 0 {
                let _ = storage_save_state(ddir, eng.cfg);
            }
        }
    }
    out_changed = (eng.state_ver != prev_ver);
    return total_out;
}

fn engine_set_deck_paused(s: DeckSlot&, paused: bool) {
    if s.active && s.slot_opened {
        if paused { let _ = g_bus.slot_pause(s.slot_handle); }
        else { let _ = g_bus.slot_play(s.slot_handle); }
    }
}

fn engine_set_paused(eng: PlayerEngine&, paused: bool) {
    eng.paused = paused;
    if !paused { eng.playing = true; }
    engine_set_deck_paused(eng.deck_a, paused);
    engine_set_deck_paused(eng.deck_b, paused);
    if eng.sink.is_open {
        if paused { let _ = eng.sink.pause(); }
        else { let _ = eng.sink.resume(); }
    }
    if paused {
        engine_capture_pos(eng);
        let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
        if ddir.len > 0 {
            let _ = storage_save_state(ddir, eng.cfg);
        }
    }
    eng.state_ver += 1;
}

fn engine_seek_active_ms(eng: PlayerEngine&, target_ms: u64) -> bool {
    let cur .= engine_cur_deck(eng);
    guard cur.active && cur.seekable else { return false; }
    let clamped = if cur.duration_ms > 0 { min(target_ms, cur.duration_ms) } else { target_ms };
    guard feeder_seek_ms(cur.feeder, clamped) else { return false; }
    cur.eof_decoded = false;
    cur.eos_marked = false;
    cur.base_pos_ms = clamped;
    cur.fed_frames = 0;
    eng.cfg.current_pos_ms = clamped;
    if cur.slot_opened {
        let _ = g_bus.slot_flush(cur.slot_handle);
        let _ = g_bus.slot_set_played_frames(cur.slot_handle, 0);
    }
    if eng.sink.is_open {
        eng.sink.flush();
    }
    cur.ts.reset();
    eng.state_ver += 1;
    return true;
}

fn engine_apply_auto_preamp(eng: PlayerEngine&) {
    if eng.cfg.auto_preamp {
        eng.eq.set_preamp(eng.eq.recommended_preamp_db());
    }
}

fn engine_u8_to_biquad(v: u8) -> kometa_dsp::BiquadKind {
    if v == 1 { return kometa_dsp::BiquadKind.Highpass; }
    if v == 2 { return kometa_dsp::BiquadKind.Bandpass; }
    if v == 3 { return kometa_dsp::BiquadKind.LowShelf; }
    if v == 4 { return kometa_dsp::BiquadKind.HighShelf; }
    if v == 5 { return kometa_dsp::BiquadKind.Peaking; }
    if v == 6 { return kometa_dsp::BiquadKind.Notch; }
    if v == 7 { return kometa_dsp::BiquadKind.Allpass; }
    return kometa_dsp::BiquadKind.Lowpass;
}

fn engine_u8_to_eq_mode(v: u8) -> kometa_dsp::EqMode {
    if v == 1 { return kometa_dsp::EqMode.Graphic10; }
    if v == 2 { return kometa_dsp::EqMode.Graphic15; }
    if v == 3 { return kometa_dsp::EqMode.Graphic31; }
    return kometa_dsp::EqMode.Parametric;
}

fn engine_eq_mode_to_u8(m: kometa_dsp::EqMode) -> u8 {
    return match m {
        Parametric => 0,
        Graphic10 => 1,
        Graphic15 => 2,
        Graphic31 => 3,
    };
}

fn engine_persist_eq_and_state(eng: const PlayerEngine&) {
    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
    guard ddir.len > 0 else { return; }
    let _ = storage_save_eq(ddir, eng.eq);
    let _ = storage_save_state(ddir, eng.cfg);
}

fn engine_apply_eq_cmd(eng: PlayerEngine&, cmd: const kometa_ipc::DaemonCmd&) -> bool {
    let k = cmd.kind;
    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
    if k == kometa_ipc::DaemonCmdKind.EqSetBypass {
        let next_b = if cmd.arg_u8 == 2 { !eng.eq.bypass } else { cmd.arg_bool };
        eng.eq.set_bypass(next_b);
    } else if k == kometa_ipc::DaemonCmdKind.EqSetPreamp {
        eng.cfg.auto_preamp = false;
        eng.cfg.active_preset_len = 0;
        eng.eq.set_preamp(cmd.arg_f64);
    } else if k == kometa_ipc::DaemonCmdKind.EqSetAutoPreamp {
        eng.cfg.auto_preamp = cmd.arg_bool;
        engine_apply_auto_preamp(eng);
    } else if k == kometa_ipc::DaemonCmdKind.EqSetMode {
        let target_mode = engine_u8_to_eq_mode(cmd.arg_u8);
        eng.cfg.eq_mode = engine_eq_mode_to_u8(target_mode);
        eng.cfg.active_preset_len = 0;
        eng.eq.switch_mode_preserve_curve(target_mode);
        if eng.cfg.auto_preamp {
            eng.eq.set_preamp(min(eng.eq.recommended_preamp_db(), eng.eq.safe_preset_preamp_db()));
        }
    } else if k == kometa_ipc::DaemonCmdKind.EqSetBand {
        let ch = if cmd.arg_u8_b == 1 {
            kometa_dsp::EqChannel.Left
        } else if cmd.arg_u8_b == 2 {
            kometa_dsp::EqChannel.Right
        } else {
            kometa_dsp::EqChannel.All
        };
        let band = kometa_dsp::EqBand {
            enabled: cmd.arg_bool,
            channel: ch,
            kind:    engine_u8_to_biquad(cmd.arg_u8_c),
            freq_hz: cmd.arg_f64,
            q:       cmd.arg_f32,
            gain_db: cmd.arg_f64_b,
        };
        if cmd.arg_i64 < 0 {
            guard eng.eq.add_band(band) >= 0 else { return false; }
        } else if cmd.arg_i64_b == 1 {
            guard eng.eq.remove_band(cmd.arg_i64) else { return false; }
        } else {
            guard eng.eq.set_band(cmd.arg_i64, band) else { return false; }
        }
        eng.cfg.active_preset_len = 0;
        engine_apply_auto_preamp(eng);
    } else if k == kometa_ipc::DaemonCmdKind.EqSetGraphicBand {
        guard cmd.arg_i64 >= 0 && cmd.arg_i64 < eng.eq.band_count else { return false; }
        var band = eng.eq.bands[cmd.arg_i64];
        band.gain_db = clamp(cmd.arg_f64, -24.0, 24.0);
        band.enabled = true;
        guard eng.eq.set_band(cmd.arg_i64, band) else { return false; }
        eng.cfg.active_preset_len = 0;
        engine_apply_auto_preamp(eng);
    } else if k == kometa_ipc::DaemonCmdKind.EqResetFlat {
        eng.eq.flatten();
        eng.cfg.auto_preamp = false;
        kometa_ipc::ipc_set_text8(eng.cfg.active_preset, eng.cfg.active_preset_len, "");
    } else if k == kometa_ipc::DaemonCmdKind.EqLoadPreset {
        let nm = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        var is_builtin = true;
        if nm == "flat" || nm == "Flat" { eng.eq.load_preset(kometa_dsp::EqPresetKind.Flat); }
        else if nm == "warm" || nm == "Warm" { eng.eq.load_preset(kometa_dsp::EqPresetKind.Warm); }
        else if nm == "vocal" || nm == "Vocal" { eng.eq.load_preset(kometa_dsp::EqPresetKind.Vocal); }
        else if nm == "bass" || nm == "BassBoost" { eng.eq.load_preset(kometa_dsp::EqPresetKind.BassBoost); }
        else if nm == "radio" || nm == "Radio" { eng.eq.load_preset(kometa_dsp::EqPresetKind.Radio); }
        else {
            is_builtin = false;
            guard ddir.len > 0 && storage_load_preset(ddir, nm, eng.eq) else { return false; }
        }
        eng.cfg.eq_mode = engine_eq_mode_to_u8(eng.eq.mode);
        kometa_ipc::ipc_set_text8(eng.cfg.active_preset, eng.cfg.active_preset_len, nm);
        if eng.cfg.auto_preamp {
            let cap_pre = min(eng.eq.recommended_preamp_db(), eng.eq.safe_preset_preamp_db());
            if is_builtin {
                eng.eq.set_preamp(min(eng.eq.preamp_db, cap_pre));
            } else {
                eng.eq.set_preamp(cap_pre);
            }
        }
    } else if k == kometa_ipc::DaemonCmdKind.EqSavePreset {
        let nm = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        guard ddir.len > 0 && storage_save_preset(ddir, nm, eng.eq) else { return false; }
        kometa_ipc::ipc_set_text8(eng.cfg.active_preset, eng.cfg.active_preset_len, nm);
    } else if k == kometa_ipc::DaemonCmdKind.EqDeletePreset {
        let nm = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        guard ddir.len > 0 && storage_delete_preset(ddir, nm) else { return false; }
        if kometa_ipc::ipc_text(eng.cfg.active_preset, eng.cfg.active_preset_len) == nm {
            kometa_ipc::ipc_set_text8(eng.cfg.active_preset, eng.cfg.active_preset_len, "");
        }
    } else {
        return false;
    }
    engine_persist_eq_and_state(eng);
    eng.state_ver += 1;
    return true;
}

fn engine_cue_deck_b(eng: PlayerEngine&, uri: const u8[:]) -> bool {
    if eng.crossfading {
        engine_finish_crossfade(eng);
    }
    let alt .= engine_alt_deck(eng);
    let alt_id: u8 = if eng.active_deck == 0 { 1 } else { 0 };
    if uri.len == 0 {
        deck_slot_close(alt);
        eng.deck_b_cued = false;
        eng.next_preopened = false;
        eng.state_ver += 1;
        return true;
    }

    var item = kometa::PlaylistItem { .. };
    let un = min(uri.len, item.uri.cap);
    for i in un { item.uri.push(uri[i]); }
    var dur_ms: i64       = 0;
    var title:  u8[..256] = [];
    if ingest_probe_local_info(uri, dur_ms, title) {
        let tn = min(title.len, item.title.cap);
        for i in tn { item.title.push(title[i]); }
        item.duration_ms = max(0, dur_ms) as! u64;
    }
    guard deck_slot_open(alt, alt_id, item, -1, eng.cfg, false, 0.0) else {
        eng.deck_b_cued = false;
        return false;
    }
    eng.deck_b_cued = true;
    eng.next_preopened = false;
    eng.state_ver += 1;
    return true;
}

fn engine_swap_decks(eng: PlayerEngine&) -> bool {
    if eng.crossfading {
        engine_finish_crossfade(eng);
        return true;
    }
    let cur .= engine_cur_deck(eng);
    let alt .= engine_alt_deck(eng);
    guard alt.active else { return false; }

    eng.deck_b_cued = false;
    eng.next_preopened = false;
    if alt.queue_idx >= 0 && alt.queue_idx < g_queue.len {
        let prev_c = g_queue.cursor;
        if g_queue.select(alt.queue_idx) && g_queue.cursor != prev_c {
            eng.queue_rev += 1;
        }
    }
    if eng.cfg.crossfade_ms == 0 || !cur.active {
        engine_finish_gapless(eng);
        eng.playing = true;
        eng.paused = false;
        eng.gen_active = false;
        if eng.sink.is_open { let _ = eng.sink.resume(); }
        eng.state_ver += 1;
        return true;
    }
    if !alt.slot_opened {
        let _ = deck_slot_ensure_mixer(alt, eng.cfg, true);
    }
    if alt.slot_opened {
        let _ = g_bus.slot_set_gain(alt.slot_handle, 0.0, false, 0);
        let _ = g_bus.slot_play(alt.slot_handle);
    }
    eng.crossfading = true;
    eng.xfade_elapsed_ms = 0.0;
    eng.xfade_dur_ms = clamp(eng.cfg.crossfade_ms, 50, 12000);
    eng.playing = true;
    eng.paused = false;
    eng.gen_active = false;
    if eng.sink.is_open { let _ = eng.sink.resume(); }
    eng.state_ver += 1;
    return true;
}

fn engine_has_dotdot_segment(path: const u8[:]) -> bool {
    var seg_start: i64 = 0;
    for b, idx in path {
        if b == '/' || b == '\\' {
            if path[seg_start..idx] == ".." {
                return true;
            }
            seg_start = idx + 1;
        }
    }
    return path[seg_start..] == "..";
}

fn engine_is_local_m3u_path(uri: const u8[:]) -> bool {
    guard uri.len > 0 else { return false; }
    var host: u8[..128] = [];
    var port: u16       = 0;
    var path: u8[..256] = [];
    guard ingest_split_url(uri, host, port, path) == IngestScheme.LocalFile else { return false; }
    return (uri.len >= 5 && ingest_eq_ci(uri[(uri.len - 5)..], ".m3u8"))
        || (uri.len >= 4 && ingest_eq_ci(uri[(uri.len - 4)..], ".m3u"));
}

fn engine_parent_dir(path: const u8[:]) -> const u8[:] {
    var last_sep: i64 = -1;
    for b, i in path {
        if b == '/' || b == '\\' { last_sep = i; }
    }
    if last_sep > 0 { return path[..last_sep]; }
    if last_sep == 0 { return path[..1]; }
    return "";
}

fn engine_load_external_m3u_into(
    path:  const u8[:],
    queue: kometa::PlaylistQueue&,
) -> i64, bool {
    guard engine_is_local_m3u_path(path) && !engine_has_dotdot_segment(path) else {
        return 0, false;
    }
    guard file_exists(path) else { return 0, false; }
    var raw: u8[>..] = [];
    guard read_file(path, raw) else { return 0, false; }
    let base_dir = engine_parent_dir(path);
    return kometa::playlist_parse_m3u(raw[..], base_dir, queue);
}

fn engine_reset_playback_for_queue(eng: PlayerEngine&) {
    deck_slot_close(eng.deck_a);
    deck_slot_close(eng.deck_b);
    eng.active_deck = 0;
    if !eng.ext.active {
        eng.playing = false;
        eng.paused = false;
    }
    eng.crossfading = false;
    eng.xfade_elapsed_ms = 0.0;
    eng.xfade_dur_ms = 0.0;
    eng.next_preopened = false;
    eng.deck_b_cued = false;
    eng.gen_active = false;
    eng.last_error_len = 0;
    eng.last_reconnecting = false;
    if eng.sink.is_open && !eng.ext.active { eng.sink.flush(); }
    eng.cfg.current_idx = if g_queue.len > 0 { g_queue.cursor } else { -1 };
    eng.cfg.current_pos_ms = 0;
}

fn engine_finalize_loaded_playlist(
    eng:       PlayerEngine&,
    ddir:      const u8[:],
    name:      const u8[:],
    auto_play: bool,
) -> bool {
    if auto_play && eng.ext.active {
        engine_deactivate_source(eng);
    }
    let q_rep = if eng.cfg.repeat_mode == 1 {
        kometa::RepeatMode.One
    } else if eng.cfg.repeat_mode == 2 {
        kometa::RepeatMode.All
    } else {
        kometa::RepeatMode.Off
    };
    g_queue.set_repeat(q_rep);
    g_queue.set_shuffle(eng.cfg.shuffle, 0x9E37_79B9_7F4A_7C15);
    for i in g_queue.len {
        engine_probe_queue_item(i);
    }
    engine_reset_playback_for_queue(eng);
    kometa_ipc::ipc_set_text8(eng.active_playlist, eng.active_playlist_len, name);
    kometa_ipc::ipc_set_text8(eng.cfg.active_playlist, eng.cfg.active_playlist_len, name);
    if ddir.len > 0 {
        let _ = storage_save_queue(ddir, g_queue);
        let _ = storage_save_state(ddir, eng.cfg);
    }
    eng.queue_rev += 1;
    eng.playlist_rev += 1;
    eng.state_ver += 1;
    if auto_play && g_queue.len > 0 {
        let _ = engine_open_at_index(eng, 0, true);
    }
    return true;
}

// Applies a typed command from HTTP/WS clients onto `eng`.
fn apply_cmd(eng: PlayerEngine&, cmd: kometa_ipc::DaemonCmd) -> bool {
    guard eng.initialized else { return false; }
    let k = cmd.kind;
    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);

    // Enforce hard SourcePolicy lockouts while an external source is active.
    if eng.ext.active {
        if k == kometa_ipc::DaemonCmdKind.RecordToggle && !eng.ext.policy.allow_record {
            return false;
        }
        if k == kometa_ipc::DaemonCmdKind.SaveClip && (!eng.ext.policy.allow_dvr || !eng.ext.policy.allow_record) {
            return false;
        }
        if k == kometa_ipc::DaemonCmdKind.SetCrossfade && !eng.ext.policy.allow_crossfade && cmd.arg_i64 > 0 {
            return false;
        }
        if (k == kometa_ipc::DaemonCmdKind.DeckCueUri || k == kometa_ipc::DaemonCmdKind.DeckSwap)
            && !eng.ext.policy.allow_crossfade
        {
            return false;
        }
    }

    if k == kometa_ipc::DaemonCmdKind.SourceActivate {
        return engine_activate_source(eng, kometa_ipc::ipc_text(cmd.text, cmd.text_len));
    }
    if k == kometa_ipc::DaemonCmdKind.SourceDeactivate {
        let was_active = eng.ext.active;
        engine_deactivate_source(eng);
        return was_active;
    }
    if k == kometa_ipc::DaemonCmdKind.SourceRestart {
        let req_id = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        var tgt:     u8[32] = [0; 32];
        var tgt_len: u8     = 0;
        if req_id.len > 0 {
            kometa_ipc::ipc_set_text8(tgt, tgt_len, req_id);
        } else if eng.ext.active {
            kometa_ipc::ipc_set_text8(tgt, tgt_len, kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len));
        }
        guard tgt_len > 0 else { return false; }
        return engine_activate_source(eng, kometa_ipc::ipc_text(tgt, tgt_len));
    }
    if k == kometa_ipc::DaemonCmdKind.SourceUiAction {
        guard eng.ext.active else { return false; }
        var uia = kometa_ipc::HostUiActionMsg { .. };
        guard sources_parse_ui_action(kometa_ipc::ipc_text(cmd.text, cmd.text_len), uia) else { return false; }
        var js: u8[>..] = [];
        guard kometa_ipc::host_ui_action_to_json(uia, js) else { return false; }
        return sources_queue_outbound_json(kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len), js[..], false);
    }
    if k == kometa_ipc::DaemonCmdKind.SetOutputDevice {
        let dev_id = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        guard dev_id.len <= 128 && !sources_has_ctrl_or_nul(dev_id) else { return false; }
        guard engine_open_output_sink(eng, dev_id) else { return false; }
        if !eng.playing || eng.paused {
            let _ = eng.sink.pause();
        }
        kometa_ipc::ipc_set_text8(eng.cfg.output_device_id, eng.cfg.output_device_id_len, dev_id);
        if ddir.len > 0 {
            let _ = storage_save_state(ddir, eng.cfg);
        }
        if eng.ext.active {
            let eid = kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len);
            let _ = sources_send_host_config(ddir, kometa_ipc::ipc_text(eng.out_dev_id, eng.out_dev_id_len), eid);
            if eng.ext.cap_dev_len > 0 {
                engine_setup_ext_capture(eng);
            }
        }
        eng.audio_devs_rev += 1;
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.RefreshAudioDevices {
        eng.audio_devs_rev += 1;
        return true;
    }

    if eng.ext.active {
        if k == kometa_ipc::DaemonCmdKind.Play {
            return sources_send_host_cmd(eng.ext, kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.Play, .. });
        }
        if k == kometa_ipc::DaemonCmdKind.Pause {
            return sources_send_host_cmd(eng.ext, kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.Pause, .. });
        }
        if k == kometa_ipc::DaemonCmdKind.Toggle {
            return sources_send_host_cmd(eng.ext, kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.Toggle, .. });
        }
        if k == kometa_ipc::DaemonCmdKind.Next {
            return sources_send_host_cmd(eng.ext, kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.Next, .. });
        }
        if k == kometa_ipc::DaemonCmdKind.Prev {
            return sources_send_host_cmd(eng.ext, kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.Prev, .. });
        }
        if k == kometa_ipc::DaemonCmdKind.SeekAbsMs {
            let tgt = max(0, cmd.arg_i64) as! u64;
            return sources_send_host_cmd(
                eng.ext,
                kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.Seek, position_ms: tgt, .. },
            );
        }
        if k == kometa_ipc::DaemonCmdKind.SeekRelMs {
            let cur_p = sources_effective_pos_ms(eng.ext) as! i64;
            let tgt = max(0, cur_p + cmd.arg_i64) as! u64;
            return sources_send_host_cmd(
                eng.ext,
                kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.Seek, position_ms: tgt, .. },
            );
        }
        if k == kometa_ipc::DaemonCmdKind.SetVolume || k == kometa_ipc::DaemonCmdKind.SetVolumeRel {
            let base_v = if eng.ext.route_mode == kometa_ipc::EXT_ROUTE_VIRTUAL_CABLE {
                eng.cfg.volume
            } else {
                (eng.ext.volume as f64) / 100.0
            };
            let next_v = if k == kometa_ipc::DaemonCmdKind.SetVolumeRel { base_v + cmd.arg_f64 } else { cmd.arg_f64 };
            eng.cfg.volume = clamp(next_v, 0.0, 2.0);
            if eng.ext.route_mode == kometa_ipc::EXT_ROUTE_VIRTUAL_CABLE {
                let _ = g_bus.set_master_gain(eng.cfg.volume as f32);
            }
            let pct = clamp((next_v * 100.0 + 0.5) as! i64, 0, 100) as! u8;
            eng.ext.volume = pct;
            let ok_v = sources_send_host_cmd(
                eng.ext,
                kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.SetVolume, volume: pct, .. },
            );
            eng.state_ver += 1;
            return ok_v;
        }
        if k == kometa_ipc::DaemonCmdKind.SetShuffle {
            eng.ext.shuffle = cmd.arg_bool;
            let ok_s = sources_send_host_cmd(
                eng.ext,
                kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.SetShuffle, enabled: cmd.arg_bool, .. },
            );
            eng.state_ver += 1;
            return ok_s;
        }
        if k == kometa_ipc::DaemonCmdKind.SetRepeat {
            let rm = clamp(cmd.arg_u8, 0, 2);
            eng.ext.repeat = rm;
            let ok_r = sources_send_host_cmd(
                eng.ext,
                kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.SetRepeat, mode: rm, .. },
            );
            eng.state_ver += 1;
            return ok_r;
        }
        if k == kometa_ipc::DaemonCmdKind.QueueJumpIndex {
            return sources_send_host_cmd(
                eng.ext,
                kometa_ipc::HostCommandMsg { command: kometa_ipc::HostCommandKind.PlayQueueIdx, index: cmd.arg_i64, .. },
            );
        }
    }

    if k == kometa_ipc::DaemonCmdKind.Play {
        if !engine_cur_deck(eng).active && !eng.gen_active && g_queue.len > 0 {
            let idx = if g_queue.cursor >= 0 { g_queue.cursor } else { 0 };
            return engine_open_at_index(eng, idx, true);
        }
        engine_set_paused(eng, false);
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.Pause { engine_set_paused(eng, true); return true; }
    if k == kometa_ipc::DaemonCmdKind.Toggle {
        if !engine_cur_deck(eng).active && !eng.gen_active && g_queue.len > 0 {
            let idx = if g_queue.cursor >= 0 { g_queue.cursor } else { 0 };
            return engine_open_at_index(eng, idx, true);
        }
        engine_set_paused(eng, !eng.paused);
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.Next {
        let prev_c = g_queue.cursor;
        let _, ok = g_queue.advance_next(false);
        guard ok else { return false; }
        if g_queue.cursor != prev_c { eng.queue_rev += 1; }
        if eng.sink.is_open { eng.sink.flush(); }
        return engine_open_at_index(eng, g_queue.cursor, true);
    }
    if k == kometa_ipc::DaemonCmdKind.Prev {
        let cur .= engine_cur_deck(eng);
        if cur.active && deck_slot_position_ms(cur) > 3000 && cur.seekable {
            return engine_seek_active_ms(eng, 0);
        }
        let prev_c = g_queue.cursor;
        let _, ok = g_queue.advance_prev();
        guard ok else { return false; }
        if g_queue.cursor != prev_c { eng.queue_rev += 1; }
        if eng.sink.is_open { eng.sink.flush(); }
        return engine_open_at_index(eng, g_queue.cursor, true);
    }
    if k == kometa_ipc::DaemonCmdKind.SeekAbsMs {
        return engine_seek_active_ms(eng, max(0, cmd.arg_i64) as! u64);
    }
    if k == kometa_ipc::DaemonCmdKind.SeekRelMs {
        let cur .= engine_cur_deck(eng);
        let now_i = deck_slot_position_ms(cur) as! i64;
        return engine_seek_active_ms(eng, max(0, now_i + cmd.arg_i64) as! u64);
    }
    if k == kometa_ipc::DaemonCmdKind.SetVolume || k == kometa_ipc::DaemonCmdKind.SetVolumeRel {
        let next_v = if k == kometa_ipc::DaemonCmdKind.SetVolumeRel { eng.cfg.volume + cmd.arg_f64 } else { cmd.arg_f64 };
        eng.cfg.volume = clamp(next_v, 0.0, 2.0);
        let _ = g_bus.set_master_gain(eng.cfg.volume as f32);
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.SetRate {
        eng.cfg.playback_rate = clamp(cmd.arg_f64, 0.25, 4.0);
        engine_sync_rates(eng);
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.SetPitchPreserve {
        eng.cfg.pitch_preserve = cmd.arg_bool;
        engine_sync_rates(eng);
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.SetCrossfade {
        eng.cfg.crossfade_ms = clamp(cmd.arg_i64, 0, 12000) as! u32;
        if cmd.arg_u8 <= 1 {
            eng.cfg.crossfade_curve = cmd.arg_u8;
        }
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.SetCrossfadeCurve { eng.cfg.crossfade_curve = clamp(cmd.arg_u8, 0, 1); eng.state_ver += 1; return true; }
    if k == kometa_ipc::DaemonCmdKind.SetSilenceTrim { eng.cfg.silence_trim = cmd.arg_bool; eng.state_ver += 1; return true; }
    if k == kometa_ipc::DaemonCmdKind.SetLufsNorm {
        eng.cfg.lufs_norm = cmd.arg_bool;
        let cur .= engine_cur_deck(eng);
        if !eng.cfg.lufs_norm {
            eng.deck_a.lufs_gain = 1.0;
            eng.deck_b.lufs_gain = 1.0;
            if !eng.crossfading && cur.active {
                deck_sync_active_gain(cur, 1.0, ENGINE_XFADE_RAMP_FR);
            }
        } else if !eng.crossfading && cur.active {
            let tgt = deck_lufs_target_gain(cur.lufs.current());
            if tgt > 0.0 {
                cur.lufs_gain = tgt;
                deck_sync_active_gain(cur, tgt, ENGINE_XFADE_RAMP_FR);
            }
        }
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.SetLimiter {
        eng.cfg.limiter_enabled = cmd.arg_bool;
        if !cmd.arg_bool { eng.limiter_active = false; }
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.SetVisTapPreEq { eng.cfg.vis_tap_pre_eq = cmd.arg_bool; eng.state_ver += 1; return true; }
    if k == kometa_ipc::DaemonCmdKind.SetRepeat {
        eng.cfg.repeat_mode = clamp(cmd.arg_u8, 0, 2);
        let rm = if eng.cfg.repeat_mode == 1 { kometa::RepeatMode.One } else if eng.cfg.repeat_mode == 2 { kometa::RepeatMode.All } else { kometa::RepeatMode.Off };
        g_queue.set_repeat(rm);
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.SetShuffle {
        eng.cfg.shuffle = cmd.arg_bool;
        g_queue.set_shuffle(cmd.arg_bool, 0x9E37_79B9_7F4A_7C15);
        eng.queue_rev += 1;
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.QueueOpenUri {
        if eng.ext.active { engine_deactivate_source(eng); }
        let uri = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        if engine_is_local_m3u_path(uri) {
            let first_idx = g_queue.len;
            let added, ok_m = engine_load_external_m3u_into(uri, g_queue);
            guard ok_m && added > 0 else { return false; }
            for i in first_idx..g_queue.len {
                engine_probe_queue_item(i);
            }
            eng.queue_rev += 1;
            if ddir.len > 0 { let _ = storage_save_queue(ddir, g_queue); }
            if eng.sink.is_open { eng.sink.flush(); }
            return engine_open_at_index(eng, first_idx, true);
        }
        guard g_queue.add(uri, "", 0) else { return false; }
        let idx = g_queue.len - 1;
        engine_probe_queue_item(idx);
        eng.queue_rev += 1;
        if ddir.len > 0 { let _ = storage_save_queue(ddir, g_queue); }
        if eng.sink.is_open { eng.sink.flush(); }
        return engine_open_at_index(eng, idx, true);
    }
    if k == kometa_ipc::DaemonCmdKind.QueueAddUri {
        let uri = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        if engine_is_local_m3u_path(uri) {
            let first_idx = g_queue.len;
            let added, ok_m = engine_load_external_m3u_into(uri, g_queue);
            guard ok_m && added > 0 else { return false; }
            for i in first_idx..g_queue.len {
                engine_probe_queue_item(i);
            }
            eng.queue_rev += 1;
            if ddir.len > 0 { let _ = storage_save_queue(ddir, g_queue); }
            eng.state_ver += 1;
            return true;
        }
        guard g_queue.add(uri, "", 0) else { return false; }
        engine_probe_queue_item(g_queue.len - 1);
        eng.queue_rev += 1;
        if ddir.len > 0 { let _ = storage_save_queue(ddir, g_queue); }
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.QueueRemoveAt {
        let pos = cmd.arg_i64;
        let cur_pos = g_queue.cursor;
        guard g_queue.remove_order_at(pos) else { return false; }
        eng.cfg.current_idx = g_queue.cursor;
        if g_queue.len == 0 {
            deck_slot_close(eng.deck_a);
            deck_slot_close(eng.deck_b);
            eng.playing = false;
            eng.paused = false;
            eng.crossfading = false;
            eng.next_preopened = false;
            eng.deck_b_cued = false;
        } else if pos == cur_pos {
            let cur .= engine_cur_deck(eng);
            if cur.active {
                if eng.sink.is_open { eng.sink.flush(); }
                let _ = engine_open_at_index(eng, g_queue.cursor, eng.playing && !eng.paused);
            }
        } else {
            let cur .= engine_cur_deck(eng);
            if cur.active { cur.queue_idx = g_queue.cursor; }
            if !eng.crossfading && eng.next_preopened {
                deck_slot_close(engine_alt_deck(eng));
                eng.next_preopened = false;
            }
        }
        if ddir.len > 0 { let _ = storage_save_queue(ddir, g_queue); }
        eng.queue_rev += 1;
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.QueueMove {
        guard g_queue.move(cmd.arg_i64, cmd.arg_i64_b) else { return false; }
        eng.cfg.current_idx = g_queue.cursor;
        let cur .= engine_cur_deck(eng);
        if cur.active { cur.queue_idx = g_queue.cursor; }
        if !eng.crossfading && eng.next_preopened {
            deck_slot_close(engine_alt_deck(eng));
            eng.next_preopened = false;
        }
        if cmd.arg_i64 != cmd.arg_i64_b {
            if ddir.len > 0 { let _ = storage_save_queue(ddir, g_queue); }
            eng.queue_rev += 1;
            eng.state_ver += 1;
        }
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.QueueClear {
        deck_slot_close(eng.deck_a);
        deck_slot_close(eng.deck_b);
        g_queue.clear();
        eng.cfg.current_idx = -1;
        eng.playing = false;
        eng.paused = false;
        eng.crossfading = false;
        eng.next_preopened = false;
        eng.deck_b_cued = false;
        if eng.sink.is_open { eng.sink.flush(); }
        if ddir.len > 0 { let _ = storage_save_queue(ddir, g_queue); }
        eng.queue_rev += 1;
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.QueueJumpIndex {
        if eng.sink.is_open { eng.sink.flush(); }
        return engine_open_at_index(eng, cmd.arg_i64, true);
    }
    if k == kometa_ipc::DaemonCmdKind.GeneratorStart {
        if eng.ext.active { engine_deactivate_source(eng); }
        let w = if cmd.arg_u8 == 1 {
            kometa_dsp::GeneratorWave.LogSweep
        } else if cmd.arg_u8 == 2 {
            kometa_dsp::GeneratorWave.WhiteNoise
        } else if cmd.arg_u8 == 3 {
            kometa_dsp::GeneratorWave.PinkNoise
        } else {
            kometa_dsp::GeneratorWave.Sine
        };
        let amp = clamp(kometa_dsp::dsp_db_to_lin(cmd.arg_f64_b), 0.0, 1.0) as f32;
        guard eng.gen.init(w, ENGINE_SAMPLE_RATE, cmd.arg_f64, amp) else { return false; }
        eng.gen_active = true;
        eng.gen_kind = cmd.arg_u8;
        eng.gen_freq_hz = cmd.arg_f64;
        eng.gen_gain_db = cmd.arg_f64_b;
        eng.playing = true;
        eng.paused = false;
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.GeneratorStop {
        eng.gen_active = false;
        eng.playing = engine_cur_deck(eng).active && !eng.paused;
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.RecordToggle {
        let mode = cmd.arg_i64;
        var ok = false;
        if mode == 1 {
            ok = if eng.dvr.recording { true } else { dvr_start_rec(eng.dvr, ddir) };
        } else if mode == 2 {
            ok = if !eng.dvr.recording { true } else { dvr_stop_rec(eng.dvr) };
        } else {
            ok = if eng.dvr.recording { dvr_stop_rec(eng.dvr) } else { dvr_start_rec(eng.dvr, ddir) };
        }
        if ok { eng.state_ver += 1; }
        return ok;
    }
    if k == kometa_ipc::DaemonCmdKind.SaveClip {
        let ok = dvr_save_clip(eng.dvr, ddir, cmd.arg_i64);
        if ok { eng.state_ver += 1; }
        return ok;
    }
    if k == kometa_ipc::DaemonCmdKind.DeckCueUri {
        if eng.ext.active { engine_deactivate_source(eng); }
        let uri = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        return engine_cue_deck_b(eng, uri);
    }
    if k == kometa_ipc::DaemonCmdKind.DeckSwap {
        if eng.ext.active { engine_deactivate_source(eng); }
        return engine_swap_decks(eng);
    }
    if k == kometa_ipc::DaemonCmdKind.PlaylistLoad {
        let arg = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        guard arg.len > 0 else { return false; }
        if storage_is_valid_preset_name(arg) {
            guard ddir.len > 0 && storage_load_playlist(ddir, arg, g_queue) else { return false; }
            return engine_finalize_loaded_playlist(eng, ddir, arg, cmd.arg_bool);
        }
        var tmp = kometa::PlaylistQueue { .. };
        let _, ok_ext = engine_load_external_m3u_into(arg, tmp);
        guard ok_ext else { return false; }
        g_queue.clear();
        for p in tmp.len {
            let idx = tmp.order[p];
            guard idx >= 0 && idx < tmp.len else { continue; }
            let it .= tmp.items[idx];
            let _ = g_queue.add(it.uri[..], it.title[..], it.duration_ms);
        }
        return engine_finalize_loaded_playlist(eng, ddir, "", cmd.arg_bool);
    }
    if k == kometa_ipc::DaemonCmdKind.PlaylistSave {
        let nm = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        guard ddir.len > 0 && storage_save_playlist(ddir, nm, g_queue) else { return false; }
        kometa_ipc::ipc_set_text8(eng.active_playlist, eng.active_playlist_len, nm);
        kometa_ipc::ipc_set_text8(eng.cfg.active_playlist, eng.cfg.active_playlist_len, nm);
        let _ = storage_save_state(ddir, eng.cfg);
        eng.playlist_rev += 1;
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.PlaylistNew || k == kometa_ipc::DaemonCmdKind.PlaylistNewPreserve {
        let nm = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        guard ddir.len > 0 && storage_create_playlist(ddir, nm) else { return false; }
        eng.playlist_rev += 1;
        eng.state_ver += 1;
        return true;
    }
    if k == kometa_ipc::DaemonCmdKind.PlaylistDelete {
        let nm = kometa_ipc::ipc_text(cmd.text, cmd.text_len);
        guard ddir.len > 0 && storage_delete_playlist(ddir, nm) else { return false; }
        if kometa_ipc::ipc_text(eng.active_playlist, eng.active_playlist_len) == nm {
            eng.active_playlist_len = 0;
            eng.cfg.active_playlist_len = 0;
            let _ = storage_save_state(ddir, eng.cfg);
        }
        eng.playlist_rev += 1;
        eng.state_ver += 1;
        return true;
    }
    return engine_apply_eq_cmd(eng, cmd);
}

fn export_snapshot_deck(cur: const DeckSlot&, out: kometa_ipc::DaemonStateSnapshot&) {
    guard cur.active else { return; }
    out.position_ms = deck_slot_position_ms(cur);
    out.duration_ms = cur.duration_ms;
    out.seekable = cur.seekable;
    out.is_live = cur.is_live;
    out.sample_rate = cur.sample_rate;
    out.channels = cur.channels;
    out.bitrate_kbps = cur.bitrate_kbps;
    out.bit_depth = cur.bit_depth;
    kometa_ipc::ipc_set_text8(out.format_name, out.format_len, cur.format_name[..cur.format_len]);
    kometa_ipc::ipc_set_text8(out.title, out.title_len, cur.title[..cur.title_len]);
    kometa_ipc::ipc_set_text16(out.uri, out.uri_len, cur.uri[..cur.uri_len]);
    kometa_ipc::ipc_set_text8(out.icy_title, out.icy_title_len, cur.feeder.icy_title[..cur.feeder.icy_len]);
}

// Exports current engine, EQ, and rolling playlist window into `out`.
fn export_snapshot(eng: const PlayerEngine&, out: kometa_ipc::DaemonStateSnapshot&) {
    out = kometa_ipc::DaemonStateSnapshot { .. };
    out.state_ver = eng.state_ver;
    out.playing = eng.playing;
    out.paused = eng.paused;
    out.crossfading = eng.crossfading;
    out.crossfade_alpha = if eng.crossfading && eng.xfade_dur_ms > 0.0 {
        clamp(eng.xfade_elapsed_ms / eng.xfade_dur_ms, 0.0, 1.0) as f32
    } else {
        0.0
    };
    out.active_deck = eng.active_deck;
    out.volume = eng.cfg.volume;
    out.playback_rate = eng.cfg.playback_rate;
    out.pitch_preserve = eng.cfg.pitch_preserve;
    out.repeat_mode = eng.cfg.repeat_mode;
    out.shuffle = eng.cfg.shuffle;
    out.crossfade_ms = eng.cfg.crossfade_ms;
    out.crossfade_curve = eng.cfg.crossfade_curve;
    out.silence_trim = eng.cfg.silence_trim;
    out.silence_trim_db = eng.cfg.silence_trim_db;
    out.lufs_norm = eng.cfg.lufs_norm;
    out.limiter_enabled = eng.cfg.limiter_enabled;
    out.vis_tap_pre_eq = eng.cfg.vis_tap_pre_eq;
    out.gen_active = eng.gen_active;
    out.gen_kind = eng.gen_kind;
    out.gen_freq_hz = eng.gen_freq_hz;
    out.gen_gain_db = eng.gen_gain_db;

    if eng.active_deck == 0 {
        export_snapshot_deck(eng.deck_a, out);
    } else {
        export_snapshot_deck(eng.deck_b, out);
    }

    out.eq_mode = engine_eq_mode_to_u8(eng.eq.mode);
    out.eq_bypass = eng.eq.bypass;
    out.eq_preamp_db = eng.eq.preamp_db;
    out.eq_auto_preamp = eng.cfg.auto_preamp;
    out.eq_peak_gain_db = -eng.eq.recommended_preamp_db();
    kometa_ipc::ipc_set_text8(out.eq_preset, out.eq_preset_len, eng.cfg.active_preset[..eng.cfg.active_preset_len]);
    let bn = clamp(eng.eq.band_count, 0, 32);
    out.eq_band_count = bn;
    for i in bn {
        let b = eng.eq.bands[i];
        let ch: u8 = if b.channel == kometa_dsp::EqChannel.Left { 1 } else if b.channel == kometa_dsp::EqChannel.Right { 2 } else { 0 };
        let kb: u8 = match b.kind {
            Lowpass => 0, Highpass => 1, Bandpass => 2, LowShelf => 3,
            HighShelf => 4, Peaking => 5, Notch => 6, Allpass => 7,
        };
        out.eq_bands[i] = kometa_ipc::EqBandDto {
            enabled: b.enabled, channel: ch, kind: kb,
            freq_hz: b.freq_hz, q: b.q, gain_db: b.gain_db,
        };
    }

    out.queue_count = g_queue.len;
    out.queue_idx = g_queue.cursor;
    let win0 = if g_queue.cursor > 4 { max(0, g_queue.cursor - 4) } else { 0 };
    out.queue_window_start = win0;
    let q_end = min(g_queue.len, win0 + kometa_ipc::SNAPSHOT_QUEUE_CAP);
    out.queue_window_len = max(0, q_end - win0);
    for i in out.queue_window_len {
        let item .= g_queue.items[g_queue.order[win0 + i]];
        kometa_ipc::ipc_set_text8(out.queue_items[i].title, out.queue_items[i].title_len, item.title[..]);
        kometa_ipc::ipc_set_text8(out.queue_items[i].uri, out.queue_items[i].uri_len, item.uri[..]);
        out.queue_items[i].duration_ms = item.duration_ms;
        out.queue_items[i].is_stream = item.is_stream;
    }
    out.reconnecting = eng.last_reconnecting;
    kometa_ipc::ipc_set_text8(out.last_error, out.last_error_len, eng.last_error[..eng.last_error_len]);
    out.recording = eng.dvr.recording;
    out.rec_ms = if eng.dvr.recording { (eng.dvr.rec_frames * 1000) / DVR_SAMPLE_RATE } else { 0 };
    out.dvr_secs = dvr_buffered_secs(eng.dvr);
    out.clip_count = eng.dvr.clip_count;
    if eng.deck_b_cued {
        if eng.active_deck == 0 && eng.deck_b.active {
            out.cued_active = true;
            kometa_ipc::ipc_set_text8(out.cued_title, out.cued_title_len, eng.deck_b.title[..eng.deck_b.title_len]);
        } else if eng.active_deck != 0 && eng.deck_a.active {
            out.cued_active = true;
            kometa_ipc::ipc_set_text8(out.cued_title, out.cued_title_len, eng.deck_a.title[..eng.deck_a.title_len]);
        }
    }
    out.queue_rev = eng.queue_rev;
    out.playlist_rev = eng.playlist_rev;
    kometa_ipc::ipc_set_text8(
        out.active_playlist,
        out.active_playlist_len,
        eng.active_playlist[..eng.active_playlist_len],
    );
    kometa_ipc::ipc_set_text8(out.out_dev_id, out.out_dev_id_len, eng.out_dev_id[..eng.out_dev_id_len]);
    out.out_dev_fallback = eng.out_dev_fallback;

    if eng.ext.active {
        out.ext_active = true;
        kometa_ipc::ipc_set_text8(out.ext_id, out.ext_id_len, eng.ext.id[..eng.ext.id_len]);
        kometa_ipc::ipc_set_text8(out.ext_name, out.ext_name_len, eng.ext.name[..eng.ext.name_len]);
        kometa_ipc::ipc_set_text8(out.ext_artist, out.ext_artist_len, eng.ext.artist[..eng.ext.artist_len]);
        kometa_ipc::ipc_set_text8(out.ext_album, out.ext_album_len, eng.ext.album[..eng.ext.album_len]);
        kometa_ipc::ipc_set_text8(
            out.ext_attrib_label,
            out.ext_attrib_label_len,
            eng.ext.attrib_label[..eng.ext.attrib_len],
        );
        kometa_ipc::ipc_set_text8(
            out.ext_attrib_url,
            out.ext_attrib_url_len,
            eng.ext.attrib_url[..eng.ext.attrib_url_len],
        );
        kometa_ipc::ipc_set_text8(out.ext_url, out.ext_url_len, eng.ext.url[..eng.ext.url_len]);
        kometa_ipc::ipc_set_text8(out.ext_cover_url, out.ext_cover_url_len, eng.ext.cover_url[..eng.ext.cover_url_len]);
        kometa_ipc::ipc_set_text8(
            out.ext_audio_badge,
            out.ext_audio_badge_len,
            eng.ext.audio_badge[..eng.ext.audio_badge_len],
        );
        kometa_ipc::ipc_set_text8(
            out.ext_device_name,
            out.ext_device_name_len,
            eng.ext.device_name[..eng.ext.device_name_len],
        );
        kometa_ipc::ipc_set_text8(out.ext_notice, out.ext_notice_len, eng.ext.notice[..eng.ext.notice_len]);
        out.ext_route_mode = eng.ext.route_mode;
        out.ext_connected = eng.ext.connected;
        out.ext_logged_in = eng.ext.logged_in;
        out.ext_is_active = eng.ext.is_active;
        out.ext_shuffle = eng.ext.shuffle;
        out.ext_repeat = eng.ext.repeat;
        out.ext_volume = eng.ext.volume;
        out.ext_pos_ms = eng.ext.pos_ms;
        out.ext_sync_mono_ms = eng.ext.sync_mono_ms;
        out.ext_speed = eng.ext.speed;
        out.ext_dur_ms = eng.ext.dur_ms;
        out.ext_actions_mask = eng.ext.actions_mask;
        out.policy_no_dvr = !eng.ext.policy.allow_dvr;
        out.policy_no_record = !eng.ext.policy.allow_record;
        out.policy_no_restream = !eng.ext.policy.allow_restream;
        out.policy_no_crossfade = !eng.ext.policy.allow_crossfade;

        let ext_title = if eng.ext.title_len > 0 {
            eng.ext.title[..eng.ext.title_len]
        } else {
            eng.ext.name[..eng.ext.name_len]
        };
        kometa_ipc::ipc_set_text8(out.title, out.title_len, ext_title);
        out.position_ms = eng.ext.pos_ms;
        out.duration_ms = eng.ext.dur_ms;
        out.sample_rate = ENGINE_SAMPLE_RATE;
        out.channels = 2;
        kometa_ipc::ipc_set_text8(
            out.format_name,
            out.format_len,
            eng.ext.audio_badge[..eng.ext.audio_badge_len],
        );
        kometa_ipc::ipc_set_text8(
            out.meta_codec,
            out.meta_codec_len,
            eng.ext.audio_badge[..eng.ext.audio_badge_len],
        );
        out.seekable = (eng.ext.actions_mask & kometa_ipc::PLUGIN_ACT_SEEK) != 0 && eng.ext.dur_ms > 0;

        let uc = clamp(g_ext_queue.upcoming_count as i64, 0, kometa_ipc::PLUGIN_QUEUE_UPCOMING_CAP);
        out.queue_count = uc;
        out.queue_idx = -1;
        out.queue_window_start = 0;
        out.queue_window_len = min(uc, kometa_ipc::SNAPSHOT_QUEUE_CAP);
        for i in out.queue_window_len {
            let qe .= g_ext_queue.upcoming[i];
            let qtitle = if qe.title_len > 0 { qe.title[..qe.title_len] } else { qe.uri[..qe.uri_len] };
            kometa_ipc::ipc_set_text8(out.queue_items[i].title, out.queue_items[i].title_len, qtitle);
            kometa_ipc::ipc_set_text8(out.queue_items[i].uri, out.queue_items[i].uri_len, qe.uri[..qe.uri_len]);
            out.queue_items[i].duration_ms = qe.duration_ms;
            out.queue_items[i].is_stream = false;
        }
    } else {
        out.meta_track_num = eng.cur_meta.track_num;
        kometa_ipc::ipc_set_text8(out.meta_genre, out.meta_genre_len, etch::genre_slice(eng.cur_meta));
        let cur .= engine_cur_deck_ro(eng);
        if cur.active {
            kometa_ipc::ipc_set_text8(out.meta_codec, out.meta_codec_len, cur.format_name[..cur.format_len]);
            out.meta_lufs_db = cur.lufs.current().short_term_lufs as f32;
        }
    }
}

// Exports all queue items (up to 128, bounded safely at 49152 JSON bytes) into `out`.
fn export_queue_text(eng: const PlayerEngine&, out: kometa_ipc::DaemonQueueText&) {
    if eng.ext.active {
        var refs: kometa_ipc::QueueItemRef[kometa_ipc::PLUGIN_QUEUE_UPCOMING_CAP] = [kometa_ipc::QueueItemRef { .. }; kometa_ipc::PLUGIN_QUEUE_UPCOMING_CAP];
        let uc = clamp(g_ext_queue.upcoming_count as i64, 0, kometa_ipc::PLUGIN_QUEUE_UPCOMING_CAP);
        for i in uc {
            let qe .= g_ext_queue.upcoming[i];
            let lbl = if qe.title_len > 0 { qe.title[..qe.title_len] } else { qe.uri[..qe.uri_len] };
            refs[i] = kometa_ipc::QueueItemRef {
                uri:         qe.uri[..qe.uri_len],
                label:       lbl,
                duration_ms: qe.duration_ms,
                is_stream:   false,
            };
        }
        let _ = kometa_ipc::ipc_encode_queue_text(eng.queue_rev, -1, uc, refs[..uc], out);
        return;
    }
    var refs: kometa_ipc::QueueItemRef[kometa::PLAYLIST_MAX_ITEMS] = [kometa_ipc::QueueItemRef { .. }; kometa::PLAYLIST_MAX_ITEMS];
    let n = clamp(g_queue.len, 0, kometa::PLAYLIST_MAX_ITEMS);
    var ref_cnt: i64 = 0;
    for i in n {
        let item_idx = g_queue.order[i];
        guard item_idx >= 0 && item_idx < g_queue.len else { continue; }
        let it .= g_queue.items[item_idx];
        let lbl = if it.title.len > 0 { it.title[..] } else { it.uri[..] };
        refs[ref_cnt] = kometa_ipc::QueueItemRef {
            uri:         it.uri[..],
            label:       lbl,
            duration_ms: it.duration_ms,
            is_stream:   it.is_stream,
        };
        ref_cnt += 1;
    }
    let _ = kometa_ipc::ipc_encode_queue_text(eng.queue_rev, g_queue.cursor, g_queue.len, refs[..ref_cnt], out);
}

// Exports discovered source plugins, policies, schemas, and masked settings into `out`.
fn export_sources_list(eng: const PlayerEngine&, out: kometa_ipc::DaemonSourcesListJson&) {
    let active_id = if eng.ext.active { kometa_ipc::ipc_text(eng.ext.id, eng.ext.id_len) } else { "" };
    let _ = sources_encode_list_json(active_id, out, eng.sources_rev);
}

// Exports enumerated render/capture audio endpoints into `out`.
fn export_audio_devices(eng: const PlayerEngine&, out: kometa_ipc::DaemonAudioDevicesJson&) {
    let _ = sources_encode_audio_devices_json(
        kometa_ipc::ipc_text(eng.cfg.output_device_id, eng.cfg.output_device_id_len),
        kometa_ipc::ipc_text(eng.out_dev_id, eng.out_dev_id_len),
        eng.out_dev_fallback,
        out,
        eng.audio_devs_rev,
    );
}

// Exports saved `.m3u8` playlist names, active playlist, and `playlist_rev` into `out`.
fn export_playlists(eng: const PlayerEngine&, out: kometa_ipc::DaemonPlaylistList&) {
    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
    if ddir.len > 0 {
        let _ = storage_list_playlists(ddir, out);
    } else {
        out = kometa_ipc::DaemonPlaylistList { .. };
    }
    out.rev = eng.playlist_rev;
    kometa_ipc::ipc_set_text8(
        out.active,
        out.active_len,
        eng.active_playlist[..eng.active_playlist_len],
    );
}

fn export_vis_deck(cur: const DeckSlot&, out: kometa_ipc::DaemonVisPacket&) {
    out.lufs_s_db = cur.lufs.current().short_term_lufs as f32;
    if cur.active {
        out.position_ms = deck_slot_position_ms(cur);
        out.duration_ms = cur.duration_ms;
    }
}

inline fn vis_quant_u8(x: f32) -> u8 {
    guard kometa_dsp::dsp_is_finite_f32(x) else { return 0; }
    return clamp((x * 255.0 + 0.5) as! i64, 0, 255) as! u8;
}

inline fn vis_quant_i8(x: f32) -> i8 {
    guard kometa_dsp::dsp_is_finite_f32(x) else { return 0; }
    let s = x * 127.0;
    let r = if s >= 0.0 { (s + 0.5) as! i64 } else { (s - 0.5) as! i64 };
    return clamp(r, -127, 127) as! i8;
}

inline fn vis_quant_i16(x: f32) -> i16 {
    guard kometa_dsp::dsp_is_finite_f32(x) else { return 0; }
    let s = x * 32767.0;
    let r = if s >= 0.0 { (s + 0.5) as! i64 } else { (s - 0.5) as! i64 };
    return clamp(r, -32767, 32767) as! i16;
}

// Packs quantized visualizer bars, stereo/M-S spectra, meters, scope, goniometer, and PCM into `out`.
fn export_vis(eng: const PlayerEngine&, out: kometa_ipc::DaemonVisPacket&) {
    out = kometa_ipc::DaemonVisPacket { .. };
    let v .= eng.last_vis;
    out.seq = eng.vis_seq;
    out.playing = eng.playing;
    out.paused = eng.paused;
    out.crossfading = eng.crossfading;
    out.crossfade_a = if eng.crossfading && eng.xfade_dur_ms > 0.0 {
        clamp(eng.xfade_elapsed_ms / eng.xfade_dur_ms, 0.0, 1.0) as f32
    } else {
        0.0
    };
    out.l_peak_db = v.l_peak_db;
    out.r_peak_db = v.r_peak_db;
    out.l_rms_db = v.l_rms_db;
    out.r_rms_db = v.r_rms_db;
    out.l_hold_db = v.l_hold_db;
    out.r_hold_db = v.r_hold_db;
    out.correlation = v.correlation;
    out.balance = v.balance;
    out.clip_l = v.clip_l;
    out.clip_r = v.clip_r;
    out.lim_active = eng.limiter_active;
    if eng.ext.active {
        out.position_ms = 0;
        out.duration_ms = 0;
    } else if eng.active_deck == 0 {
        export_vis_deck(eng.deck_a, out);
    } else {
        export_vis_deck(eng.deck_b, out);
    }
    let nb = min(v.band_count, kometa_ipc::VIS_BAND_CAP);
    out.band_count = nb as! u8;
    for i in nb {
        out.levels_q[i] = vis_quant_u8(v.levels[i]);
        out.peaks_q[i] = vis_quant_u8(v.peaks[i]);
        out.levels_l_q[i] = vis_quant_u8(v.levels_l[i]);
        out.levels_r_q[i] = vis_quant_u8(v.levels_r[i]);
        out.levels_mid_q[i] = vis_quant_u8(v.levels_mid[i]);
        out.levels_side_q[i] = vis_quant_u8(v.levels_side[i]);
    }
    let ns = min(v.scope_len, kometa_ipc::VIS_SCOPE_CAP);
    out.scope_len = ns as! u8;
    for i in ns {
        out.scope_q[i] = vis_quant_i8(v.scope_wave[i]);
        out.scope_r_q[i] = vis_quant_i8(v.scope_r[i]);
    }
    let ng = min(v.goniometer_len, kometa_ipc::VIS_GONIO_CAP);
    out.gonio_len = ng as! u8;
    for i in ng {
        out.gonio_x[i] = vis_quant_i8(v.goniometer_x[i]);
        out.gonio_y[i] = vis_quant_i8(v.goniometer_y[i]);
    }
    out.bass_energy = vis_quant_u8(v.bass_energy);
    out.mid_energy = vis_quant_u8(v.mid_energy);
    out.high_energy = vis_quant_u8(v.high_energy);
    out.beat_pulse = vis_quant_u8(v.beat_pulse);
    let np = clamp(v.pcm_len, 0, kometa_ipc::VIS_PCM_CAP);
    out.pcm_len = np as! u16;
    for i in np {
        out.pcm_l_q[i] = vis_quant_i16(v.pcm_l[i]);
        out.pcm_r_q[i] = vis_quant_i16(v.pcm_r[i]);
    }
}
