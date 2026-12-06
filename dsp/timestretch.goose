// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose freestanding WSOLA (Waveform Similarity Overlap-Add) stereo time-stretcher.
// Preserves pitch over `[0.25x, 4.0x]` playback speed with stereo phase locking.
// Zero heap allocations, zero libm, zero os, `wasm32`-clean.
namespace kometa_dsp;

import std;
import .math;

const TS_MIN_RATE:   f64 = 0.25;
const TS_MAX_RATE:   f64 = 4.0;
const TS_MIN_SR:     u32 = 8000;
const TS_MAX_SR:     u32 = 192000;
const TS_IN_CAP:     i64 = 6144;
const TS_MAX_WIN:    i64 = 1280;
const TS_MAX_HOP:    i64 = 640;
const TS_MAX_SEEK:   i64 = 320;
const TS_CORR_EPS:   f64 = 1e-9;
const TS_SAMPLE_MIN: f32 = -1.0;
const TS_SAMPLE_MAX: f32 = 1.0;

// Stateful zero-allocation WSOLA stereo time-stretcher.
struct TimeStretchStereo {
    sample_rate:  u32       = 48000,
    rate:         f64       = 1.0,
    win_len:      i64       = 960,
    hop_out:      i64       = 480,
    seek_max:     i64       = 240,
    active_wsola: bool      = false,
    primed:       bool      = false,
    frac_in_pos:  f64       = 0.0,
    in_len:       i64       = 0,
    out_read:     i64       = 0,
    out_len:      i64       = 0,
    in_l:         f32[6144] = [0.0; 6144],
    in_r:         f32[6144] = [0.0; 6144],
    ola_l:        f32[640]  = [0.0; 640],
    ola_r:        f32[640]  = [0.0; 640],
    ref_mono:     f32[640]  = [0.0; 640],
    out_l:        f32[640]  = [0.0; 640],
    out_r:        f32[640]  = [0.0; 640],
    hann:         f32[1280] = [0.0; 1280],
}

// Clears queued input/output/overlap state while preserving `sample_rate`, `rate`, and Hann window.
fn reset(ts: TimeStretchStereo&) {
    ts.active_wsola = ts.rate != 1.0;
    ts.primed = false;
    ts.frac_in_pos = 0.0;
    ts.in_len = 0;
    ts.out_read = 0;
    ts.out_len = 0;
    for i in 0..TS_MAX_HOP {
        ts.ola_l[i] = 0.0;
        ts.ola_r[i] = 0.0;
        ts.ref_mono[i] = 0.0;
    }
}

// Initializes `ts` for `sample_rate` Hz (`[8000, 192000]`) and initial tempo `rate` (`[0.25, 4.0]`).
fn init(ts: TimeStretchStereo&, sample_rate: u32, rate: f64 = 1.0) -> bool {
    guard sample_rate >= TS_MIN_SR && sample_rate <= TS_MAX_SR else { return false; }
    guard dsp_is_finite(rate) && rate > 0.0 else { return false; }

    let target_win = ((sample_rate as i64) * 20) / 1000;
    let win = clamp(2 * (target_win / 2), 256, TS_MAX_WIN);
    let hop = win / 2;
    let seek = clamp(win / 4, 32, TS_MAX_SEEK);

    ts.sample_rate = sample_rate;
    ts.win_len = win;
    ts.hop_out = hop;
    ts.seek_max = seek;
    ts.rate = clamp(rate, TS_MIN_RATE, TS_MAX_RATE);

    for i in 0..win {
        let w = 0.5 * (1.0 - dsp_cos(DSP_TAU * i / win));
        ts.hann[i] = w as f32;
    }

    ts.reset();
    return true;
}

// Sets tempo factor clamped to `[0.25, 4.0]` without discarding buffered state.
fn set_rate(ts: TimeStretchStereo&, rate: f64) -> bool {
    guard dsp_is_finite(rate) && rate > 0.0 else { return false; }
    ts.rate = clamp(rate, TS_MIN_RATE, TS_MAX_RATE);
    if ts.rate != 1.0 {
        ts.active_wsola = true;
    }
    return true;
}

checkfree fn ts_copy_drain(sl: const f32[:], sr: const f32[:], dst: f32[:], take: i64) {
    guard take > 0 && take <= sl.len && take <= sr.len && take * 2 <= dst.len else {
        return;
    }
    for i in 0..take {
        let di = i * 2;
        dst[di] = sl[i];
        dst[di + 1] = sr[i];
    }
}

fn ts_drain_out(ts: TimeStretchStereo&, out_pcm: f32[:], out_frames: i64, out_written: i64&) {
    let r0 = ts.out_read;
    let avail = ts.out_len - r0;
    let w0 = out_written;
    let room = out_frames - w0;
    let take = min(avail, room);
    guard take > 0 && r0 >= 0 && r0 + take <= TS_MAX_HOP
        && w0 >= 0 && (w0 + take) * 2 <= out_pcm.len
    else {
        return;
    }
    ts_copy_drain(ts.out_l[r0..r0 + take], ts.out_r[r0..r0 + take], out_pcm[w0 * 2..], take);
    ts.out_read = r0 + take;
    out_written = w0 + take;
    if ts.out_read == ts.out_len {
        ts.out_read = 0;
        ts.out_len = 0;
    }
}

fn ts_score_candidate(
    in_l:     const f32[:],
    in_r:     const f32[:],
    ref_mono: const f32[:],
    cand:     i64,
    hop:      i64,
    ref_e:    f64,
) -> f64 {
    guard cand >= 0 && cand + hop <= in_l.len && cand + hop <= in_r.len && hop <= ref_mono.len else {
        return -2.0;
    }
    var dot:    f64 = 0.0;
    var cand_e: f64 = 0.0;
    for j in 0..hop {
        let m: f64 = 0.5 * ((in_l[cand + j] as f64) + in_r[cand + j]);
        let r: f64 = ref_mono[j];
        dot += m * r;
        cand_e += m * m;
    }
    let denom = dsp_sqrt(ref_e * cand_e);
    if denom <= TS_CORR_EPS {
        return 0.0;
    }
    return dot / denom;
}

fn ts_find_best_offset(ts: const TimeStretchStereo&, ideal: i64) -> i64 {
    let hop = ts.hop_out;
    let lo = max(0, ideal - ts.seek_max);
    let hi = min(ideal + ts.seek_max, ts.in_len - ts.win_len);
    guard lo <= hi else { return clamp(ideal, 0, max(0, ts.in_len - ts.win_len)); }

    var ref_e: f64 = 0.0;
    for j in 0..hop {
        let r: f64 = ts.ref_mono[j];
        ref_e += r * r;
    }
    if ref_e <= TS_CORR_EPS {
        return clamp(ideal, lo, hi);
    }

    var best_pos:   i64 = clamp(ideal, lo, hi);
    var best_score: f64 = -2.0;

    // Coarse search (step 2) followed by +/-2 fine refinement around best candidate.
    var pos = lo;
    while pos <= hi {
        let s = ts_score_candidate(ts.in_l[..], ts.in_r[..], ts.ref_mono[..], pos, hop, ref_e);
        if s > best_score {
            best_score = s;
            best_pos = pos;
        }
        pos += 2;
    }
    let fine_lo = max(lo, best_pos - 2);
    let fine_hi = min(hi, best_pos + 2);
    for fpos in fine_lo..fine_hi + 1 {
        let s = ts_score_candidate(ts.in_l[..], ts.in_r[..], ts.ref_mono[..], fpos, hop, ref_e);
        if s > best_score {
            best_score = s;
            best_pos = fpos;
        }
    }
    return best_pos;
}

checkfree fn ts_compact_input(ts: TimeStretchStereo&, drop: i64) {
    let len = ts.in_len;
    guard drop > 0 && len > 0 && len <= ts.in_l.len && len <= ts.in_r.len else { return; }
    let actual_drop = min(drop, len);
    let rem = len - actual_drop;
    for i in 0..rem {
        let src_i = actual_drop + i;
        if src_i < len {
            ts.in_l[i] = ts.in_l[src_i];
            ts.in_r[i] = ts.in_r[src_i];
        }
    }
    ts.in_len = rem;
    ts.frac_in_pos -= actual_drop;
    if ts.frac_in_pos < 0.0 {
        ts.frac_in_pos = 0.0;
    }
}

fn ts_synthesize_hop(ts: TimeStretchStereo&) -> bool {
    let hop = ts.hop_out;
    let win = ts.win_len;
    guard hop > 0 && hop <= TS_MAX_HOP && win == hop * 2 && ts.out_len == 0 else {
        return false;
    }

    if !ts.primed {
        guard ts.in_len >= win else { return false; }
        for i in 0..hop {
            ts.out_l[i] = ts.in_l[i];
            ts.out_r[i] = ts.in_r[i];
            let w_tail = ts.hann[hop + i];
            let nl = ts.in_l[hop + i];
            let nr = ts.in_r[hop + i];
            ts.ola_l[i] = nl * w_tail;
            ts.ola_r[i] = nr * w_tail;
            ts.ref_mono[i] = (0.5 * ((nl as f64) + nr)) as f32;
        }
        ts.out_read = 0;
        ts.out_len = hop;
        ts.frac_in_pos = hop * ts.rate;
        ts.primed = true;
        return true;
    }

    let ideal: i64 = (ts.frac_in_pos + 0.5) as! i64;
    let hi_needed = ideal + ts.seek_max + win;
    guard ts.in_len >= hi_needed else { return false; }

    let cand = ts_find_best_offset(ts, ideal);
    guard cand >= 0 && cand + win <= ts.in_len else { return false; }

    for i in 0..hop {
        let w_head = ts.hann[i];
        let w_tail = ts.hann[hop + i];
        let ol = ts.ola_l[i] + ts.in_l[cand + i] * w_head;
        let or_ = ts.ola_r[i] + ts.in_r[cand + i] * w_head;
        ts.out_l[i] = dsp_sanitize_f32(ol, TS_SAMPLE_MIN, TS_SAMPLE_MAX);
        ts.out_r[i] = dsp_sanitize_f32(or_, TS_SAMPLE_MIN, TS_SAMPLE_MAX);

        let nl = ts.in_l[cand + hop + i];
        let nr = ts.in_r[cand + hop + i];
        ts.ola_l[i] = nl * w_tail;
        ts.ola_r[i] = nr * w_tail;
        ts.ref_mono[i] = (0.5 * ((nl as f64) + nr)) as f32;
    }

    ts.out_read = 0;
    ts.out_len = hop;
    ts.frac_in_pos += hop * ts.rate;

    let next_ideal: i64 = (ts.frac_in_pos + 0.5) as! i64;
    let drop = next_ideal - ts.seek_max;
    if drop > 0 {
        ts_compact_input(ts, drop);
    }
    return true;
}

// Processes interleaved stereo `in_pcm` into `out_pcm`, returning `(in_frames_consumed, out_frames_written)`.
fn process_stereo(ts: TimeStretchStereo&, in_pcm: const f32[:], out_pcm: f32[:]) -> i64, i64 {
    let in_frames = in_pcm.len / 2;
    let out_frames = out_pcm.len / 2;
    guard out_frames > 0 && out_frames * 2 <= out_pcm.len else { return 0, 0; }

    var out_written: i64 = 0;
    var in_consumed: i64 = 0;

    if ts.out_read < ts.out_len {
        ts_drain_out(ts, out_pcm, out_frames, out_written);
    }

    if ts.rate == 1.0 && !ts.active_wsola && ts.in_len == 0 && ts.out_len == 0 {
        let n = min(in_frames, out_frames - out_written);
        for f in 0..n {
            let si = f * 2;
            let di = (out_written + f) * 2;
            out_pcm[di] = dsp_sanitize_f32(in_pcm[si], TS_SAMPLE_MIN, TS_SAMPLE_MAX);
            out_pcm[di + 1] = dsp_sanitize_f32(in_pcm[si + 1], TS_SAMPLE_MIN, TS_SAMPLE_MAX);
        }
        return n, out_written + n;
    }

    ts.active_wsola = true;
    while out_written < out_frames {
        let room_in = TS_IN_CAP - ts.in_len;
        let feed_n = min(in_frames - in_consumed, room_in);
        if feed_n > 0 && ts.in_len >= 0 && ts.in_len + feed_n <= TS_IN_CAP {
            for f in 0..feed_n {
                let si = (in_consumed + f) * 2;
                let di = ts.in_len + f;
                ts.in_l[di] = dsp_sanitize_f32(in_pcm[si], TS_SAMPLE_MIN, TS_SAMPLE_MAX);
                ts.in_r[di] = dsp_sanitize_f32(in_pcm[si + 1], TS_SAMPLE_MIN, TS_SAMPLE_MAX);
            }
            ts.in_len += feed_n;
            in_consumed += feed_n;
        }

        if ts.out_read == ts.out_len {
            if !ts_synthesize_hop(ts) {
                break;
            }
        }
        ts_drain_out(ts, out_pcm, out_frames, out_written);
    }

    return in_consumed, out_written;
}
