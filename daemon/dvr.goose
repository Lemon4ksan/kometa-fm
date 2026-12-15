// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// 15-second rolling DVR PCM ring buffer, instant WAV clip saver, and live WAV stream recorder.
namespace kometa_daemon;

import std;
import os;
import binary;

const DVR_SAMPLE_RATE:   u32         = 48000;
const DVR_CHANNELS:      u16         = 2;
const DVR_DEFAULT_SECS:  i64         = 15;
const DVR_RING_SECS:     i64         = 15;
const DVR_CAP_FRAMES:    i64         = 48000 * 15;
const DVR_CAP_SAMPLES:   i64         = 48000 * 15 * 2;
const DVR_STAGE_FLUSH:   i64         = 32768;
const DVR_CLIP_CHUNK_FR: i64         = 16384;
const DVR_CLIPS_DIR:     const u8[:] = "clips";

// Single-daemon global DVR/staging buffers (zero stack bloat on callers).
var g_dvr_pcm:   i16[>..]    = [];
var g_rec_stage: u8[..65536] = [];

// Stateful tracker for the 15-second DVR ring and live WAV session recording.
struct DvrRecorder {
    total_frames:  u64     = 0,
    recording:     bool    = false,
    rec_frames:    u64     = 0,
    rec_bytes:     u64     = 0,
    clip_seq:      u32     = 0,
    clip_count:    u16     = 0,
    raw_path:      u8[512] = [0; 512],
    raw_path_len:  u16     = 0,
    wav_path:      u8[512] = [0; 512],
    wav_path_len:  u16     = 0,
    last_clip:     u8[512] = [0; 512],
    last_clip_len: u16     = 0,
    last_dvr_secs: u16     = 0,
    last_rec_secs: u64     = 0,
}

fn dvr_reset(dvr: DvrRecorder&) {
    dvr = DvrRecorder { .. };
    g_dvr_pcm.clear();
    g_rec_stage.clear();
}

fn dvr_buffered_secs(dvr: const DvrRecorder&) -> u16 {
    guard dvr.total_frames > 0 else { return 0; }
    let sr: u64 = DVR_SAMPLE_RATE;
    let secs = (dvr.total_frames + sr - 1) / sr;
    return min(secs, DVR_RING_SECS as u64) as! u16;
}

inline fn dvr_f32_to_i16(v: f32) -> i16 {
    let scaled = clamp(v * 32767.0, -32768.0, 32767.0);
    if scaled >= 0.0 {
        return (scaled + 0.5) as! i16;
    }
    return (scaled - 0.5) as! i16;
}

inline fn dvr_push_i16le<B>(out: B&, s: i16) {
    let u = s as! u16;
    out.push((u & 0xFF) as! u8);
    out.push(((u >> 8) & 0xFF) as! u8);
}

inline fn dvr_write_u16le<B>(out: B&, v: u16) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
}

inline fn dvr_write_u32le<B>(out: B&, v: u32) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 24) & 0xFF) as! u8);
}

fn dvr_write_wav_header<B>(out: B&, data_bytes: u64) {
    out.clear();
    let max_payload: u64 = 0xFFFF_FFFF - 36;
    let db = min(data_bytes, max_payload) as! u32;
    let riff_sz:   u32 = 36 + db;
    let byte_rate: u32 = DVR_SAMPLE_RATE * DVR_CHANNELS * 2;
    let align:     u16 = DVR_CHANNELS * 2;

    out.append("RIFF");
    dvr_write_u32le(out, riff_sz);
    out.append("WAVEfmt ");
    dvr_write_u32le(out, 16);
    dvr_write_u16le(out, 1);
    dvr_write_u16le(out, DVR_CHANNELS);
    dvr_write_u32le(out, DVR_SAMPLE_RATE);
    dvr_write_u32le(out, byte_rate);
    dvr_write_u16le(out, align);
    dvr_write_u16le(out, 16);
    out.append("data");
    dvr_write_u32le(out, db);
}

fn dvr_ensure_clips_dir<B>(ddir: const u8[:], out_dir: B&) -> bool {
    guard ddir.len > 0 else { return false; }
    guard make_dir(ddir) else { return false; }
    out_dir.clear();
    out_dir.append(ddir);
    let last = ddir[ddir.len - 1];
    if last != '/' && last != '\\' {
        out_dir.push('/');
    }
    out_dir.append(DVR_CLIPS_DIR);
    return make_dir(out_dir[..]);
}

fn dvr_set_buf_text(dst: u8[512]&, out_len: u16&, s: const u8[:]) {
    let n = min(s.len, 511);
    if n > 0 {
        dst[..n].copy_from(s[..n]);
    }
    out_len = n as! u16;
}

fn dvr_buf_text(buf: const u8[512]&, len: u16) -> const u8[:] {
    let n = clamp(len as i64, 0, 511);
    return buf[..n];
}

fn dvr_make_name<B>(
    dvr:    DvrRecorder&,
    cdir:   const u8[:],
    prefix: const u8[:],
    ext:    const u8[:],
    out:    B&,
) {
    dvr.clip_seq += 1;
    let ts = max(0, time() as! i64);
    out.clear();
    out.append(cdir);
    out.push('/');
    out.append(prefix);
    out.append(str(ts));
    out.push('_');
    out.append(str(dvr.clip_seq));
    out.append(ext);
}

fn dvr_flush_rec_stage(dvr: DvrRecorder&) -> bool {
    guard g_rec_stage.len > 0 else { return true; }
    let rpath = dvr_buf_text(dvr.raw_path, dvr.raw_path_len);
    guard rpath.len > 0 else {
        g_rec_stage.clear();
        return false;
    }
    let ok = append_file(rpath, g_rec_stage[..]);
    g_rec_stage.clear();
    return ok;
}

// Appends interleaved stereo `f32` PCM frames into the 15s DVR ring and active recorder.
// Returns `true` when whole-second DVR or recording counters advanced cleanly.
fn dvr_push_stereo(dvr: DvrRecorder&, pcm: const f32[:]) -> bool {
    let frames = pcm.len / 2;
    guard frames > 0 else { return false; }

    for f in frames {
        let sl = dvr_f32_to_i16(pcm[f * 2]);
        let sr = dvr_f32_to_i16(pcm[f * 2 + 1]);
        if g_dvr_pcm.len < DVR_CAP_SAMPLES {
            g_dvr_pcm.push(sl);
            g_dvr_pcm.push(sr);
        } else {
            let slot = (dvr.total_frames % (DVR_CAP_FRAMES as u64)) as! i64;
            g_dvr_pcm[slot * 2] = sl;
            g_dvr_pcm[slot * 2 + 1] = sr;
        }
        dvr.total_frames += 1;

        if dvr.recording {
            if g_rec_stage.len + 4 > g_rec_stage.cap {
                if !dvr_flush_rec_stage(dvr) {
                    dvr.recording = false;
                }
            }
            if dvr.recording && g_rec_stage.len + 4 <= g_rec_stage.cap {
                dvr_push_i16le(g_rec_stage, sl);
                dvr_push_i16le(g_rec_stage, sr);
                dvr.rec_frames += 1;
                dvr.rec_bytes += 4;
            }
        }
    }

    if dvr.recording && g_rec_stage.len >= DVR_STAGE_FLUSH {
        if !dvr_flush_rec_stage(dvr) {
            dvr.recording = false;
        }
    }

    var ticked = false;
    let cur_dvr_s = dvr_buffered_secs(dvr);
    if cur_dvr_s != dvr.last_dvr_secs {
        dvr.last_dvr_secs = cur_dvr_s;
        ticked = true;
    }
    if dvr.recording {
        let cur_rec_s = dvr.rec_frames / DVR_SAMPLE_RATE;
        if cur_rec_s != dvr.last_rec_secs {
            dvr.last_rec_secs = cur_rec_s;
            ticked = true;
        }
    }
    return ticked;
}

// Begins live stereo WAV recording into `<data_dir>/clips/rec_*.wav`.
fn dvr_start_rec(dvr: DvrRecorder&, ddir: const u8[:]) -> bool {
    guard !dvr.recording else { return false; }
    var cdir: u8[..512] = [];
    guard dvr_ensure_clips_dir(ddir, cdir) else { return false; }

    let seq_save = dvr.clip_seq;
    var wpath: u8[..512] = [];
    dvr_make_name(dvr, cdir[..], "rec_", ".wav", wpath);
    dvr.clip_seq = seq_save;
    var rpath: u8[..512] = [];
    dvr_make_name(dvr, cdir[..], "rec_", ".pcm.tmp", rpath);

    let _ = delete_file(rpath[..]);
    guard write_file(rpath[..], "") else { return false; }

    g_rec_stage.clear();
    dvr_set_buf_text(dvr.raw_path, dvr.raw_path_len, rpath[..]);
    dvr_set_buf_text(dvr.wav_path, dvr.wav_path_len, wpath[..]);
    dvr.recording = true;
    dvr.rec_frames = 0;
    dvr.rec_bytes = 0;
    dvr.last_rec_secs = 0;
    return true;
}

// Stops live recording, finalizes the RIFF WAV header, and atomically writes the clip file.
fn dvr_stop_rec(dvr: DvrRecorder&) -> bool {
    guard dvr.recording else { return false; }
    dvr.recording = false;

    let flushed = dvr_flush_rec_stage(dvr);
    let rpath = dvr_buf_text(dvr.raw_path, dvr.raw_path_len);
    let wpath = dvr_buf_text(dvr.wav_path, dvr.wav_path_len);
    guard flushed && rpath.len > 0 && wpath.len > 0 else {
        if rpath.len > 0 { let _ = delete_file(rpath); }
        dvr.raw_path_len = 0;
        dvr.wav_path_len = 0;
        return false;
    }

    var tmp_wav: u8[..512] = [];
    tmp_wav.append(wpath);
    tmp_wav.append(".tmp");
    let _ = delete_file(tmp_wav[..]);

    var hdr: u8[..64] = [];
    dvr_write_wav_header(hdr, dvr.rec_bytes);
    guard write_file(tmp_wav[..], hdr[..]) else {
        let _ = delete_file(tmp_wav[..]);
        let _ = delete_file(rpath);
        dvr.raw_path_len = 0;
        return false;
    }

    var chunk: u8[>..] = [];
    var off:   i64     = 0;
    let total_b = dvr.rec_bytes as! i64;
    var copy_ok = true;
    while off < total_b {
        chunk.clear();
        let n = read_file(rpath, off, 65536, chunk);
        if n <= 0 {
            copy_ok = false;
            break;
        }
        if !append_file(tmp_wav[..], chunk[..]) {
            copy_ok = false;
            break;
        }
        off += n;
    }

    let _ = delete_file(rpath);
    dvr.raw_path_len = 0;
    if !copy_ok || !rename_file(tmp_wav[..], wpath) {
        let _ = delete_file(tmp_wav[..]);
        return false;
    }

    dvr_set_buf_text(dvr.last_clip, dvr.last_clip_len, wpath);
    dvr.clip_count += 1;
    dvr.rec_frames = 0;
    dvr.rec_bytes = 0;
    return true;
}

// Writes the last `req_secs` (1..15, default 15) from the DVR ring to `<data_dir>/clips/clip_*.wav`.
fn dvr_save_clip(dvr: DvrRecorder&, ddir: const u8[:], req_secs: i64) -> bool {
    let cap_fr = DVR_CAP_FRAMES as u64;
    let avail = min(dvr.total_frames, cap_fr);
    guard avail > 0 else { return false; }

    var cdir: u8[..512] = [];
    guard dvr_ensure_clips_dir(ddir, cdir) else { return false; }

    let secs = if req_secs <= 0 { DVR_DEFAULT_SECS } else { clamp(req_secs, 1, DVR_RING_SECS) };
    let want_fr = (secs as u64) * DVR_SAMPLE_RATE;
    let take_fr = min(avail, want_fr);
    let data_bytes = take_fr * 4;
    let start_fr = dvr.total_frames - take_fr;

    var wpath: u8[..512] = [];
    dvr_make_name(dvr, cdir[..], "clip_", ".wav", wpath);
    var tmp_wav: u8[..512] = [];
    tmp_wav.append(wpath[..]);
    tmp_wav.append(".tmp");
    let _ = delete_file(tmp_wav[..]);

    var hdr: u8[..64] = [];
    dvr_write_wav_header(hdr, data_bytes);
    guard write_file(tmp_wav[..], hdr[..]) else {
        let _ = delete_file(tmp_wav[..]);
        return false;
    }

    var chunk: u8[..(DVR_CLIP_CHUNK_FR * 4)] = [];
    let take_fr_i64 = take_fr as! i64;
    var written: i64 = 0;
    while written < take_fr_i64 {
        chunk.clear();
        let batch = min(DVR_CLIP_CHUNK_FR, take_fr_i64 - written);
        for i in batch {
            let slot = ((start_fr + (written as u64) + (i as u64)) % cap_fr) as! i64;
            let idx = slot * 2;
            if idx + 1 < g_dvr_pcm.len {
                dvr_push_i16le(chunk, g_dvr_pcm[idx]);
                dvr_push_i16le(chunk, g_dvr_pcm[idx + 1]);
            } else {
                dvr_push_i16le(chunk, 0);
                dvr_push_i16le(chunk, 0);
            }
        }
        if !append_file(tmp_wav[..], chunk[..]) {
            let _ = delete_file(tmp_wav[..]);
            return false;
        }
        written += batch;
    }

    guard rename_file(tmp_wav[..], wpath[..]) else {
        let _ = delete_file(tmp_wav[..]);
        return false;
    }
    dvr_set_buf_text(dvr.last_clip, dvr.last_clip_len, wpath[..]);
    dvr.clip_count += 1;
    return true;
}
