// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose console-agnostic audio visualizer engine: log-spaced spectrum bands with
// asymmetric attack/decay and peak-hold gravity, stereo Peak/RMS/Hold/Clip meters,
// phase correlation & L/R balance, triggered oscilloscope, and M/S Lissajous goniometer.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero libm, zero os.
namespace kometa_dsp;

import std;
import .math;
import .fft;
import .scope;

const VIS_MAX_BANDS:      i64 = 128;
const VIS_MAX_SCOPE:      i64 = 512;
const VIS_MAX_GONIOMETER: i64 = 256;
const VIS_MAX_PCM:        i64 = 512;
const VIS_PCM_TARGET_HZ:  i64 = 24000;
const VIS_PCM_RING_CAP:   i64 = 512;
const VIS_PCM_RING_MASK:  i64 = 511;
const VIS_FLUX_BANDS:     i64 = 32;
const VIS_RING_CAP:       i64 = 2048;
const VIS_RING_MASK:      i64 = 2047;
const VIS_CLIP_THRESH:    f32 = 0.9999;
const VIS_CORR_EPS:       f64 = 1e-12;
const VIS_DB_FLOOR:       f32 = -120.0;

// Configuration parameters for `VisualizerEngine`.
struct VisualizerConfig {
    band_count:            i64 = 64,
    min_hz:                f32 = 20.0,
    max_hz:                f32 = 20000.0,
    attack_ms:             f32 = 15.0,
    decay_ms:              f32 = 180.0,
    peak_hold_duration_ms: f32 = 600.0,
    peak_fall_per_sec:     f32 = 0.8,
    scope_len:             i64 = 256,
    goniometer_len:        i64 = 128,
    fft_size:              i64 = 2048,
}

// Console-agnostic visualization frame emitted by `VisualizerEngine.step`.
struct VisualizerSnapshot {
    band_count:     i64      = 0,
    levels:         f32[128] = [0.0; 128],
    levels_l:       f32[128] = [0.0; 128],
    levels_r:       f32[128] = [0.0; 128],
    levels_mid:     f32[128] = [0.0; 128],
    levels_side:    f32[128] = [0.0; 128],
    peaks:          f32[128] = [0.0; 128],
    l_peak_db:      f32      = VIS_DB_FLOOR,
    r_peak_db:      f32      = VIS_DB_FLOOR,
    l_rms_db:       f32      = VIS_DB_FLOOR,
    r_rms_db:       f32      = VIS_DB_FLOOR,
    l_hold_db:      f32      = VIS_DB_FLOOR,
    r_hold_db:      f32      = VIS_DB_FLOOR,
    clip_l:         bool     = false,
    clip_r:         bool     = false,
    correlation:    f32      = 0.0,
    balance:        f32      = 0.0,
    bass_energy:    f32      = 0.0,
    mid_energy:     f32      = 0.0,
    high_energy:    f32      = 0.0,
    beat_pulse:     f32      = 0.0,
    scope_len:      i64      = 0,
    scope_wave:     f32[512] = [0.0; 512],
    scope_r:        f32[512] = [0.0; 512],
    goniometer_len: i64      = 0,
    goniometer_x:   f32[256] = [0.0; 256],
    goniometer_y:   f32[256] = [0.0; 256],
    pcm_len:        i64      = 0,
    pcm_l:          f32[512] = [0.0; 512],
    pcm_r:          f32[512] = [0.0; 512],
}

// Stateful zero-allocation audio analysis and ballistics engine.
struct VisualizerEngine {
    cfg:          VisualizerConfig = VisualizerConfig { .. },
    sample_rate:  u32              = 48000,
    initialized:  bool             = false,
    plan:         FftPlan          = FftPlan { .. },
    ws:           FftWorkspace     = FftWorkspace { .. },
    ws_r:         FftWorkspace     = FftWorkspace { .. },
    scope:        ScopeBuffer      = ScopeBuffer { .. },
    scope_r:      ScopeBuffer      = ScopeBuffer { .. },
    ring_l:       f32[2048]        = [0.0; 2048],
    ring_r:       f32[2048]        = [0.0; 2048],
    ring_pos:     i64              = 0,
    ring_filled:  i64              = 0,
    acc_l_peak:   f32              = 0.0,
    acc_r_peak:   f32              = 0.0,
    acc_l_sq:     f64              = 0.0,
    acc_r_sq:     f64              = 0.0,
    acc_lr_dot:   f64              = 0.0,
    acc_frames:   i64              = 0,
    acc_clip_l:   bool             = false,
    acc_clip_r:   bool             = false,
    levels:       f32[128]         = [0.0; 128],
    levels_l:     f32[128]         = [0.0; 128],
    levels_r:     f32[128]         = [0.0; 128],
    levels_mid:   f32[128]         = [0.0; 128],
    levels_side:  f32[128]         = [0.0; 128],
    peaks:        f32[128]         = [0.0; 128],
    peak_hold_ms: f32[128]         = [0.0; 128],
    bass_sm:      f32              = 0.0,
    mid_sm:       f32              = 0.0,
    high_sm:      f32              = 0.0,
    prev_flux:    f32[32]          = [0.0; 32],
    flux_avg:     f32              = 0.0,
    beat_pulse:   f32              = 0.0,
    pcm_ring_l:   f32[512]         = [0.0; 512],
    pcm_ring_r:   f32[512]         = [0.0; 512],
    pcm_ring_pos: i64              = 0,
    pcm_pending:  i64              = 0,
    pcm_phase:    i64              = 0,
    pcm_sum_l:    f32              = 0.0,
    pcm_sum_r:    f32              = 0.0,
    pcm_sum_n:    i64              = 0,
    l_hold_db:    f32              = VIS_DB_FLOOR,
    r_hold_db:    f32              = VIS_DB_FLOOR,
    l_hold_ms:    f32              = 0.0,
    r_hold_ms:    f32              = 0.0,
    l_peak_sm:    f32              = VIS_DB_FLOOR,
    r_peak_sm:    f32              = VIS_DB_FLOOR,
    l_rms_sm:     f32              = VIS_DB_FLOOR,
    r_rms_sm:     f32              = VIS_DB_FLOOR,
    corr_sm:      f32              = 0.0,
    bal_sm:       f32              = 0.0,
}

fn vis_valid_config(cfg: const VisualizerConfig&) -> bool {
    guard cfg.band_count >= 1 && cfg.band_count <= VIS_MAX_BANDS else { return false; }
    guard cfg.scope_len >= 0 && cfg.scope_len <= VIS_MAX_SCOPE else { return false; }
    guard cfg.goniometer_len >= 0 && cfg.goniometer_len <= VIS_MAX_GONIOMETER else { return false; }
    guard dsp_is_finite_f32(cfg.min_hz) && dsp_is_finite_f32(cfg.max_hz)
        && cfg.min_hz > 0.0 && cfg.max_hz > cfg.min_hz
    else {
        return false;
    }
    guard cfg.fft_size >= FFT_MIN_SIZE && cfg.fft_size <= FFT_MAX_SIZE
        && (cfg.fft_size & (cfg.fft_size - 1)) == 0
    else {
        return false;
    }
    return dsp_is_finite_f32(cfg.attack_ms) && cfg.attack_ms >= 0.0
        && dsp_is_finite_f32(cfg.decay_ms) && cfg.decay_ms >= 0.0
        && dsp_is_finite_f32(cfg.peak_hold_duration_ms) && cfg.peak_hold_duration_ms >= 0.0
        && dsp_is_finite_f32(cfg.peak_fall_per_sec) && cfg.peak_fall_per_sec >= 0.0;
}

// Clears analysis rings, ballistics, and meter holds while keeping `cfg`.
fn reset(v: VisualizerEngine&) {
    v.ring_pos = 0;
    v.ring_filled = 0;
    v.acc_l_peak = 0.0;
    v.acc_r_peak = 0.0;
    v.acc_l_sq = 0.0;
    v.acc_r_sq = 0.0;
    v.acc_lr_dot = 0.0;
    v.acc_frames = 0;
    v.acc_clip_l = false;
    v.acc_clip_r = false;
    v.scope = ScopeBuffer { .. };
    v.scope_r = ScopeBuffer { .. };
    for i in 0..VIS_RING_CAP {
        v.ring_l[i] = 0.0;
        v.ring_r[i] = 0.0;
    }
    for i in 0..VIS_MAX_BANDS {
        v.levels[i] = 0.0;
        v.levels_l[i] = 0.0;
        v.levels_r[i] = 0.0;
        v.levels_mid[i] = 0.0;
        v.levels_side[i] = 0.0;
        v.peaks[i] = 0.0;
        v.peak_hold_ms[i] = 0.0;
    }
    for i in 0..VIS_FLUX_BANDS {
        v.prev_flux[i] = 0.0;
    }
    for i in 0..VIS_PCM_RING_CAP {
        v.pcm_ring_l[i] = 0.0;
        v.pcm_ring_r[i] = 0.0;
    }
    v.bass_sm = 0.0;
    v.mid_sm = 0.0;
    v.high_sm = 0.0;
    v.flux_avg = 0.0;
    v.beat_pulse = 0.0;
    v.pcm_ring_pos = 0;
    v.pcm_pending = 0;
    v.pcm_phase = 0;
    v.pcm_sum_l = 0.0;
    v.pcm_sum_r = 0.0;
    v.pcm_sum_n = 0;
    v.l_hold_db = VIS_DB_FLOOR;
    v.r_hold_db = VIS_DB_FLOOR;
    v.l_hold_ms = 0.0;
    v.r_hold_ms = 0.0;
    v.l_peak_sm = VIS_DB_FLOOR;
    v.r_peak_sm = VIS_DB_FLOOR;
    v.l_rms_sm = VIS_DB_FLOOR;
    v.r_rms_sm = VIS_DB_FLOOR;
    v.corr_sm = 0.0;
    v.bal_sm = 0.0;
    for i in 0..FFT_MAX_HALF + 1 {
        v.ws.mag_db[i] = VIS_DB_FLOOR;
        v.ws_r.mag_db[i] = VIS_DB_FLOOR;
    }
}

// Initializes `v` with `cfg`. Returns `false` if `cfg` contains out-of-range fields.
fn init(v: VisualizerEngine&, cfg: VisualizerConfig = VisualizerConfig { .. }) -> bool {
    guard vis_valid_config(cfg) else { return false; }
    guard v.plan.init(cfg.fft_size, FftWindowKind.Hann) else { return false; }
    v.cfg = cfg;
    v.sample_rate = 48000;
    v.initialized = true;
    v.reset();
    return true;
}

// Reconfigures `v` in place, rebuilding the FFT plan only when `fft_size` changes.
fn set_config(v: VisualizerEngine&, cfg: VisualizerConfig) -> bool {
    guard vis_valid_config(cfg) else { return false; }
    if !v.initialized || cfg.fft_size != v.cfg.fft_size {
        guard v.plan.init(cfg.fft_size, FftWindowKind.Hann) else { return false; }
        v.reset();
    }
    v.cfg = cfg;
    v.initialized = true;
    return true;
}

// Feeds interleaved stereo `f32` PCM frames (`L, R, ...`) into the visualizer ring and meters.
fn feed_stereo(v: VisualizerEngine&, interleaved_pcm: const f32[:], sample_rate: u32) {
    guard v.initialized && sample_rate >= 8000 && sample_rate <= 384000 else { return; }
    if v.sample_rate != sample_rate {
        v.pcm_phase = 0;
        v.pcm_sum_l = 0.0;
        v.pcm_sum_r = 0.0;
        v.pcm_sum_n = 0;
    }
    v.sample_rate = sample_rate;
    v.scope.push_stereo_split(v.scope_r, interleaved_pcm);

    let frames = interleaved_pcm.len / 2;
    guard frames > 0 && frames * 2 <= interleaved_pcm.len else { return; }

    var pos = v.ring_pos & VIS_RING_MASK;
    var filled = clamp(v.ring_filled, 0, VIS_RING_CAP);
    var pcm_pos = v.pcm_ring_pos & VIS_PCM_RING_MASK;
    var pcm_pend = clamp(v.pcm_pending, 0, VIS_PCM_RING_CAP);
    let sr_i64: i64 = sample_rate;
    let target_hz = min(sr_i64, VIS_PCM_TARGET_HZ);

    for f in 0..frames {
        let si = f * 2;
        let rl = interleaved_pcm[si];
        let rr = interleaved_pcm[si + 1];

        if dsp_is_finite_f32(rl) && (rl >= VIS_CLIP_THRESH || rl <= -VIS_CLIP_THRESH) {
            v.acc_clip_l = true;
        }
        if dsp_is_finite_f32(rr) && (rr >= VIS_CLIP_THRESH || rr <= -VIS_CLIP_THRESH) {
            v.acc_clip_r = true;
        }

        let cl = dsp_sanitize_f32(rl, -1.0, 1.0);
        let cr = dsp_sanitize_f32(rr, -1.0, 1.0);

        v.ring_l[pos] = cl;
        v.ring_r[pos] = cr;
        pos = (pos + 1) & VIS_RING_MASK;
        if filled < VIS_RING_CAP {
            filled += 1;
        }

        v.pcm_sum_l += cl;
        v.pcm_sum_r += cr;
        v.pcm_sum_n += 1;
        v.pcm_phase += target_hz;
        if v.pcm_phase >= sr_i64 {
            v.pcm_phase -= sr_i64;
            let denom_n: f32 = v.pcm_sum_n;
            let inv_n:   f32 = 1.0 / denom_n;
            v.pcm_ring_l[pcm_pos] = clamp(v.pcm_sum_l * inv_n, -1.0, 1.0);
            v.pcm_ring_r[pcm_pos] = clamp(v.pcm_sum_r * inv_n, -1.0, 1.0);
            pcm_pos = (pcm_pos + 1) & VIS_PCM_RING_MASK;
            if pcm_pend < VIS_PCM_RING_CAP {
                pcm_pend += 1;
            }
            v.pcm_sum_l = 0.0;
            v.pcm_sum_r = 0.0;
            v.pcm_sum_n = 0;
        }

        let al = if cl < 0.0 { -cl } else { cl };
        let ar = if cr < 0.0 { -cr } else { cr };
        if al > v.acc_l_peak { v.acc_l_peak = al; }
        if ar > v.acc_r_peak { v.acc_r_peak = ar; }
        let dl: f64 = cl;
        let dr: f64 = cr;
        v.acc_l_sq += dl * dl;
        v.acc_r_sq += dr * dr;
        v.acc_lr_dot += dl * dr;
    }

    v.ring_pos = pos;
    v.ring_filled = filled;
    v.pcm_ring_pos = pcm_pos;
    v.pcm_pending = pcm_pend;
    v.acc_frames += frames;
}

inline fn vis_smooth_alpha(dt_ms: f32, tau_ms: f32) -> f32 {
    if dt_ms <= 0.0 {
        return 0.0;
    }
    if tau_ms <= 0.5 {
        return 1.0;
    }
    let a = 1.0 - dsp_exp2(-(dt_ms / tau_ms) * DSP_INV_LN2);
    return clamp(a as f32, 0.0, 1.0);
}

inline fn vis_step_peak_hold_db(
    cur_db:   f32,
    hold_db:  f32&,
    hold_ms:  f32&,
    hold_dur: f32,
    dt_ms:    f32,
) {
    if cur_db >= hold_db {
        hold_db = cur_db;
        hold_ms = hold_dur;
    } else if hold_ms > dt_ms {
        hold_ms -= dt_ms;
    } else {
        let fall_dt = dt_ms - hold_ms;
        hold_ms = 0.0;
        let drop_db = fall_dt * 0.012; // ~12 dB/s fallback
        hold_db = max(cur_db, max(VIS_DB_FLOOR, hold_db - drop_db));
    }
}

checkfree fn vis_fill_ring_window(
    ring:     const f32[:],
    ring_pos: i64,
    avail:    i64,
    fft_n:    i64,
    out_win:  f32[:],
) {
    let lead_zeros = fft_n - avail;
    guard ring.len == VIS_RING_CAP && fft_n <= out_win.len && avail >= 0 && lead_zeros >= 0 && lead_zeros <= out_win.len else {
        return;
    }
    for i in 0..lead_zeros {
        out_win[i] = 0.0;
    }
    if avail > 0 {
        let start = (ring_pos - avail + VIS_RING_CAP) & VIS_RING_MASK;
        for i in 0..avail {
            let idx = (start + i) & VIS_RING_MASK;
            let dst = lead_zeros + i;
            if dst >= 0 && dst < out_win.len {
                out_win[dst] = ring[idx];
            }
        }
    }
}

checkfree fn vis_complex_combine_db(
    re_l:       const f32[:],
    im_l:       const f32[:],
    re_r:       const f32[:],
    im_r:       const f32[:],
    scale_l:    f64,
    scale_r:    f64,
    bins:       i64,
    dc_scale:   f64,
    ac_scale:   f64,
    out_mag_db: f32[:],
) {
    guard bins >= 2
        && bins <= re_l.len && bins <= im_l.len
        && bins <= re_r.len && bins <= im_r.len
        && bins <= out_mag_db.len
    else {
        return;
    }
    let half = bins - 1;
    for k in 0..bins {
        let re = (re_l[k] * scale_l + re_r[k] * scale_r) as f32;
        let im = (im_l[k] * scale_l + im_r[k] * scale_r) as f32;
        let norm = if k == 0 || k == half { dc_scale } else { ac_scale };
        out_mag_db[k] = fft_bin_to_db(re, im, norm, 0.0, 0.0);
    }
}

inline fn vis_smooth_val(cur: f32, target: f32, a_atk: f32, a_dec: f32) -> f32 {
    let alpha = if target >= cur { a_atk } else { a_dec };
    return clamp(cur + (target - cur) * alpha, 0.0, 1.0);
}

checkfree fn vis_smooth_bands(
    raw:   const f32[:],
    state: f32[:],
    out:   f32[:],
    bands: i64,
    a_atk: f32,
    a_dec: f32,
) {
    guard bands >= 0 && bands <= raw.len && bands <= state.len && bands <= out.len else { return; }
    for b in 0..bands {
        let next = vis_smooth_val(state[b], clamp(raw[b], 0.0, 1.0), a_atk, a_dec);
        state[b] = next;
        out[b] = next;
    }
}

fn vis_band_energy(mag_db: const f32[:], sample_rate: u32, lo_hz: f32, hi_hz: f32) -> f32 {
    guard mag_db.len >= 2 && sample_rate > 0 else { return 0.0; }
    let sr_f64:  f64 = sample_rate;
    let nyquist: f64 = sr_f64 * 0.5;
    let lo:      f64 = lo_hz;
    let req_hi:  f64 = hi_hz;
    let hi:      f64 = if req_hi > nyquist { nyquist } else { req_hi };
    guard lo > 0.0 && hi > lo else { return 0.0; }

    let half:     i64 = mag_db.len - 1;
    let half_f64: f64 = half;
    let bin_lo = clamp(fft_ceil_nonneg(lo * half_f64 / nyquist), 1, half);
    let bin_hi = clamp((hi * half_f64 / nyquist) as! i64, bin_lo, half);
    var peak_db: f32 = FFT_DB_FLOOR;
    for k in bin_lo..bin_hi + 1 {
        let v = mag_db[k];
        if dsp_is_finite_f32(v) && v > peak_db {
            peak_db = v;
        }
    }
    return clamp((peak_db - FFT_BAND_MIN_DB) / (FFT_BAND_MAX_DB - FFT_BAND_MIN_DB), 0.0, 1.0);
}

// Advances ballistics by `dt_ms` milliseconds and writes a console-agnostic snapshot to `out`.
fn step(v: VisualizerEngine&, dt_ms: f32, out: VisualizerSnapshot&) {
    guard v.initialized else { return; }
    let dt = if dsp_is_finite_f32(dt_ms) && dt_ms >= 0.0 { dt_ms } else { 0.0 };
    let bands = v.cfg.band_count;
    out.band_count = bands;
    let had_new_frames = v.acc_frames > 0;

    // 1. 2-FFT spectrum (L and R) + linear complex derivation for Mono, Mid, Side, 3-band energy & beat flux.
    let fft_n = v.cfg.fft_size;
    let avail = min(v.ring_filled, fft_n);
    var win_tmp: f32[2048] = [0.0; 2048];
    vis_fill_ring_window(v.ring_l[..], v.ring_pos, avail, fft_n, win_tmp[..]);
    let bins_l, ok_l = v.plan.analyze_pcm(v.ws, win_tmp[..fft_n], 0.0);

    vis_fill_ring_window(v.ring_r[..], v.ring_pos, avail, fft_n, win_tmp[..]);
    let bins_r, ok_r = v.plan.analyze_pcm(v.ws_r, win_tmp[..fft_n], 0.0);

    var raw_mono:  f32[128] = [0.0; 128];
    var raw_l:     f32[128] = [0.0; 128];
    var raw_r:     f32[128] = [0.0; 128];
    var raw_mid:   f32[128] = [0.0; 128];
    var raw_side:  f32[128] = [0.0; 128];
    var raw_bass:  f32      = 0.0;
    var raw_mid_e: f32      = 0.0;
    var raw_high:  f32      = 0.0;
    var pulse_in:  f32      = 0.0;

    if ok_l && ok_r && bins_l >= 2 && bins_r == bins_l {
        let bins = bins_l;
        let sr_f: f32 = v.sample_rate;
        let _ = fft_bin_log_bands(v.ws.mag_db[..bins], sr_f, v.cfg.min_hz, v.cfg.max_hz, raw_l[..bands]);
        let _ = fft_bin_log_bands(v.ws_r.mag_db[..bins], sr_f, v.cfg.min_hz, v.cfg.max_hz, raw_r[..bands]);

        let use_blackman = v.plan.window_kind == FftWindowKind.Blackman;
        let win_gain: f64 = if use_blackman { FFT_BLACKMAN_A0 } else { 0.5 };
        let dc_scale: f64 = fft_n * win_gain;
        let ac_scale: f64 = fft_n * (win_gain * 0.5);
        var mag_tmp: f32[1025] = [FFT_DB_FLOOR; 1025];

        vis_complex_combine_db(v.ws.re[..], v.ws.im[..], v.ws_r.re[..], v.ws_r.im[..], 0.5, 0.5, bins, dc_scale, ac_scale, mag_tmp[..]);
        let _ = fft_bin_log_bands(mag_tmp[..bins], sr_f, v.cfg.min_hz, v.cfg.max_hz, raw_mono[..bands]);
        raw_bass = vis_band_energy(mag_tmp[..bins], v.sample_rate, 20.0, 250.0);
        raw_mid_e = vis_band_energy(mag_tmp[..bins], v.sample_rate, 250.0, 4000.0);
        raw_high = vis_band_energy(mag_tmp[..bins], v.sample_rate, 4000.0, 20000.0);

        if had_new_frames {
            var flux_bands: f32[32] = [0.0; 32];
            let _ = fft_bin_log_bands(mag_tmp[..bins], sr_f, 20.0, 16000.0, flux_bands[..]);
            var flux: f32 = 0.0;
            for k in 0..VIS_FLUX_BANDS {
                let d = flux_bands[k] - v.prev_flux[k];
                if d > 0.0 {
                    let w: f32 = if k < 16 { 1.5 } else { 1.0 };
                    flux += d * w;
                }
                v.prev_flux[k] = flux_bands[k];
            }
            let onset = max(0.0, flux - v.flux_avg * 1.15);
            let denom = max(v.flux_avg * 1.5, 0.5);
            pulse_in = clamp(onset / denom, 0.0, 1.0);
            let f_a = vis_smooth_alpha(dt, 400.0);
            v.flux_avg = clamp(v.flux_avg + (flux - v.flux_avg) * f_a, 0.0, 64.0);
        }

        vis_complex_combine_db(v.ws.re[..], v.ws.im[..], v.ws_r.re[..], v.ws_r.im[..], DSP_INV_SQRT2, DSP_INV_SQRT2, bins, dc_scale, ac_scale, mag_tmp[..]);
        let _ = fft_bin_log_bands(mag_tmp[..bins], sr_f, v.cfg.min_hz, v.cfg.max_hz, raw_mid[..bands]);

        vis_complex_combine_db(v.ws.re[..], v.ws.im[..], v.ws_r.re[..], v.ws_r.im[..], -DSP_INV_SQRT2, DSP_INV_SQRT2, bins, dc_scale, ac_scale, mag_tmp[..]);
        let _ = fft_bin_log_bands(mag_tmp[..bins], sr_f, v.cfg.min_hz, v.cfg.max_hz, raw_side[..bands]);
    }

    let a_atk = vis_smooth_alpha(dt, v.cfg.attack_ms);
    let a_dec = vis_smooth_alpha(dt, v.cfg.decay_ms);
    vis_smooth_bands(raw_mono[..], v.levels[..], out.levels[..], bands, a_atk, a_dec);
    vis_smooth_bands(raw_l[..], v.levels_l[..], out.levels_l[..], bands, a_atk, a_dec);
    vis_smooth_bands(raw_r[..], v.levels_r[..], out.levels_r[..], bands, a_atk, a_dec);
    vis_smooth_bands(raw_mid[..], v.levels_mid[..], out.levels_mid[..], bands, a_atk, a_dec);
    vis_smooth_bands(raw_side[..], v.levels_side[..], out.levels_side[..], bands, a_atk, a_dec);

    for b in 0..bands {
        let next = v.levels[b];
        if next >= v.peaks[b] {
            v.peaks[b] = next;
            v.peak_hold_ms[b] = v.cfg.peak_hold_duration_ms;
        } else if v.peak_hold_ms[b] > dt {
            v.peak_hold_ms[b] -= dt;
        } else {
            let fall_dt = dt - v.peak_hold_ms[b];
            v.peak_hold_ms[b] = 0.0;
            let band_fall = v.cfg.peak_fall_per_sec * (fall_dt * 0.001);
            v.peaks[b] = clamp(max(next, v.peaks[b] - band_fall), 0.0, 1.0);
        }
        out.peaks[b] = v.peaks[b];
    }

    v.bass_sm = vis_smooth_val(v.bass_sm, raw_bass, a_atk, a_dec);
    v.mid_sm = vis_smooth_val(v.mid_sm, raw_mid_e, a_atk, a_dec);
    v.high_sm = vis_smooth_val(v.high_sm, raw_high, a_atk, a_dec);
    if had_new_frames && pulse_in > v.beat_pulse {
        v.beat_pulse = pulse_in;
    } else {
        let b_dec = vis_smooth_alpha(dt, 140.0);
        v.beat_pulse = clamp(v.beat_pulse * (1.0 - b_dec), 0.0, 1.0);
    }
    out.bass_energy = v.bass_sm;
    out.mid_energy = v.mid_sm;
    out.high_energy = v.high_sm;
    out.beat_pulse = v.beat_pulse;

    // 2. Stereo Peak, RMS, Phase Correlation & M/S Balance.
    var hold_in_l: f32 = v.l_peak_sm;
    var hold_in_r: f32 = v.r_peak_sm;
    if v.acc_frames > 0 {
        let l_pk = dsp_lin_to_db(v.acc_l_peak) as f32;
        let r_pk = dsp_lin_to_db(v.acc_r_peak) as f32;
        let l_rms = dsp_sqrt(v.acc_l_sq / v.acc_frames);
        let r_rms = dsp_sqrt(v.acc_r_sq / v.acc_frames);
        let l_rms_db = dsp_lin_to_db(l_rms) as f32;
        let r_rms_db = dsp_lin_to_db(r_rms) as f32;

        let m_atk = vis_smooth_alpha(dt, 8.0);
        let m_dec = vis_smooth_alpha(dt, 140.0);
        v.l_peak_sm += (l_pk - v.l_peak_sm) * (if l_pk >= v.l_peak_sm { m_atk } else { m_dec });
        v.r_peak_sm += (r_pk - v.r_peak_sm) * (if r_pk >= v.r_peak_sm { m_atk } else { m_dec });
        v.l_rms_sm += (l_rms_db - v.l_rms_sm) * (if l_rms_db >= v.l_rms_sm { m_atk } else { m_dec });
        v.r_rms_sm += (r_rms_db - v.r_rms_sm) * (if r_rms_db >= v.r_rms_sm { m_atk } else { m_dec });
        hold_in_l = max(l_pk, v.l_peak_sm);
        hold_in_r = max(r_pk, v.r_peak_sm);

        let energy_prod = dsp_sqrt(v.acc_l_sq * v.acc_r_sq);
        let corr: f32 = if energy_prod > VIS_CORR_EPS {
            clamp((v.acc_lr_dot / energy_prod) as f32, -1.0, 1.0)
        } else {
            0.0
        };
        let rms_sum = l_rms + r_rms;
        let bal: f32 = if rms_sum > VIS_CORR_EPS {
            clamp(((r_rms - l_rms) / rms_sum) as f32, -1.0, 1.0)
        } else {
            0.0
        };
        let c_a = vis_smooth_alpha(dt, 20.0);
        v.corr_sm = clamp(v.corr_sm + (corr - v.corr_sm) * c_a, -1.0, 1.0);
        v.bal_sm = clamp(v.bal_sm + (bal - v.bal_sm) * c_a, -1.0, 1.0);

        out.clip_l = v.acc_clip_l;
        out.clip_r = v.acc_clip_r;
        v.acc_l_peak = 0.0;
        v.acc_r_peak = 0.0;
        v.acc_l_sq = 0.0;
        v.acc_r_sq = 0.0;
        v.acc_lr_dot = 0.0;
        v.acc_frames = 0;
        v.acc_clip_l = false;
        v.acc_clip_r = false;
    } else {
        out.clip_l = false;
        out.clip_r = false;
        let m_dec = vis_smooth_alpha(dt, 140.0);
        v.l_peak_sm += (VIS_DB_FLOOR - v.l_peak_sm) * m_dec;
        v.r_peak_sm += (VIS_DB_FLOOR - v.r_peak_sm) * m_dec;
        v.l_rms_sm += (VIS_DB_FLOOR - v.l_rms_sm) * m_dec;
        v.r_rms_sm += (VIS_DB_FLOOR - v.r_rms_sm) * m_dec;
        hold_in_l = v.l_peak_sm;
        hold_in_r = v.r_peak_sm;
    }

    vis_step_peak_hold_db(hold_in_l, v.l_hold_db, v.l_hold_ms, v.cfg.peak_hold_duration_ms, dt);
    vis_step_peak_hold_db(hold_in_r, v.r_hold_db, v.r_hold_ms, v.cfg.peak_hold_duration_ms, dt);

    out.l_peak_db = v.l_peak_sm;
    out.r_peak_db = v.r_peak_sm;
    out.l_rms_db = v.l_rms_sm;
    out.r_rms_db = v.r_rms_sm;
    out.l_hold_db = v.l_hold_db;
    out.r_hold_db = v.r_hold_db;
    out.correlation = v.corr_sm;
    out.balance = v.bal_sm;

    // 3. Triggered stereo oscilloscope frame (Left in `scope_wave`, Right in `scope_r`).
    let slen = v.cfg.scope_len;
    out.scope_len = slen;
    if slen > 0 {
        if !v.scope.capture_triggered_stereo(v.scope_r, out.scope_wave[..slen], out.scope_r[..slen]) {
            for i in 0..slen {
                out.scope_wave[i] = 0.0;
                out.scope_r[i] = 0.0;
            }
        }
    }

    // 4. Stereo M/S Lissajous goniometer studio projection: X = (R - L)/sqrt(2), Y = (L + R)/sqrt(2).
    let glen = min(v.cfg.goniometer_len, v.ring_filled);
    out.goniometer_len = glen;
    if glen > 0 {
        let gstart = (v.ring_pos - glen + VIS_RING_CAP) & VIS_RING_MASK;
        for i in 0..glen {
            let idx = (gstart + i) & VIS_RING_MASK;
            let l = v.ring_l[idx];
            let r = v.ring_r[idx];
            out.goniometer_x[i] = clamp(((r - l) * DSP_INV_SQRT2) as f32, -1.0, 1.0);
            out.goniometer_y[i] = clamp(((l + r) * DSP_INV_SQRT2) as f32, -1.0, 1.0);
        }
    }

    // 5. Continuous downsampled (~24 kHz) stereo PCM delta emitted since previous `step()`.
    let plen = clamp(v.pcm_pending, 0, VIS_MAX_PCM);
    out.pcm_len = plen;
    if plen > 0 {
        let pstart = (v.pcm_ring_pos - plen + VIS_PCM_RING_CAP) & VIS_PCM_RING_MASK;
        for i in 0..plen {
            let idx = (pstart + i) & VIS_PCM_RING_MASK;
            out.pcm_l[i] = v.pcm_ring_l[idx];
            out.pcm_r[i] = v.pcm_ring_r[idx];
        }
        v.pcm_pending = 0;
    }
}
