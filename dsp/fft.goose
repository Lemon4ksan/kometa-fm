// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation in-place Radix-2 Cooley-Tukey FFT, Hann windowing,
// and log-spaced spectrum band analyzer with exponential temporal smoothing.
namespace kometa_dsp;

import std;
import .math;

const FFT_MIN_SIZE:  i64 = 64;
const FFT_MAX_SIZE:  i64 = 2048;
const FFT_MAX_HALF:  i64 = 1024;
const FFT_MAX_BANDS: i64 = 128;

const FFT_MIN_LOG2:      i64 = 6;
const FFT_MAX_LOG2:      i64 = 11;
const FFT_ZERO_F32:      f32 = 0.0;
const FFT_ONE_F32:       f32 = 1.0;
const FFT_DB_FLOOR:      f32 = -100.0;
const FFT_DB_CEIL:       f32 = 0.0;
const FFT_BAND_MIN_DB:   f32 = -80.0;
const FFT_BAND_MAX_DB:   f32 = 0.0;
const FFT_MAX_SMOOTHING: f32 = 0.99;
const FFT_SAMPLE_LIMIT:  f32 = 1000.0;

struct FftPlan {
    size:       i64       = 0,
    log2_size:  i64       = 0,
    hann:       f32[2048] = [0.0; 2048],
    twiddle_re: f32[1024] = [0.0; 1024],
    twiddle_im: f32[1024] = [0.0; 1024],
}

struct FftWorkspace {
    re:     f32[2048] = [0.0; 2048],
    im:     f32[2048] = [0.0; 2048],
    mag_db: f32[1025] = [-120.0; 1025],
}

// Initializes an in-place Radix-2 FFT plan for `size` (power of two in `[64, 2048]`).
// Precomputes the Hann analysis window and twiddle factors using freestanding math
// so per-frame transforms execute with zero trigonometric calls.
//
// Example:
//   var plan = FftPlan {};
//   assert(fft_plan_init(plan, 1024));
fn fft_plan_init(plan: FftPlan&, size: i64) -> bool {
    guard size >= FFT_MIN_SIZE && size <= FFT_MAX_SIZE && (size & (size - 1)) == 0 else {
        plan.size = 0;
        plan.log2_size = 0;
        return false;
    }

    var log2_n: i64 = 0;
    var tmp = size;
    while tmp > 1 {
        tmp >>= 1;
        log2_n += 1;
    }

    plan.size = size;
    plan.log2_size = log2_n;

    let denom: f64 = (size - 1) as f64;
    for i in 0..size {
        let phase: f64 = DSP_TAU * (i as f64) / denom;
        plan.hann[i] = (0.5 * (1.0 - dsp_cos(phase))) as f32;
    }
    for i in size..FFT_MAX_SIZE {
        plan.hann[i] = FFT_ZERO_F32;
    }

    let half = size >> 1;
    let n_f64: f64 = size as f64;
    for k in 0..half {
        let angle: f64 = -DSP_TAU * (k as f64) / n_f64;
        plan.twiddle_re[k] = dsp_cos(angle) as f32;
        plan.twiddle_im[k] = dsp_sin(angle) as f32;
    }
    for k in half..FFT_MAX_HALF {
        plan.twiddle_re[k] = FFT_ZERO_F32;
        plan.twiddle_im[k] = FFT_ZERO_F32;
    }
    return true;
}

// Performs in-place bit-reversal permutation on `re[0..n]` and `im[0..n]`.
checkfree fn fft_bit_reverse(re: f32[:], im: f32[:], n: i64) {
    guard n >= FFT_MIN_SIZE && n <= FFT_MAX_SIZE else {
        return;
    }
    var j: i64 = 0;
    for i in 1..n {
        var bit: i64 = n >> 1;
        while bit > 0 && (j & bit) != 0 {
            j ^= bit;
            bit >>= 1;
        }
        j ^= bit;
        if i < j && i >= 0 && j >= 0 && i < re.len && i < im.len && j < re.len && j < im.len {
            let tmp_re = re[i];
            re[i] = re[j];
            re[j] = tmp_re;
            let tmp_im = im[i];
            im[i] = im[j];
            im[j] = tmp_im;
        }
    }
}

// Executes one Radix-2 Cooley-Tukey decimation-in-time butterfly stage.
checkfree fn fft_butterfly_stage(
    plan:     const FftPlan&,
    re:       f32[:],
    im:       f32[:],
    n:        i64,
    half_len: i64,
    step:     i64,
) {
    let group_len = half_len << 1;
    guard half_len > 0 && group_len > 0 && group_len <= n && step > 0 else {
        return;
    }
    var base: i64 = 0;
    while base + group_len <= n {
        var tw_idx: i64 = 0;
        for k in 0..half_len {
            let idx0 = base + k;
            let idx1 = idx0 + half_len;
            let tw = tw_idx % FFT_MAX_HALF;
            let wr = plan.twiddle_re[tw];
            let wi = plan.twiddle_im[tw];
            if idx0 >= 0 && idx1 >= 0 && idx0 < re.len && idx0 < im.len && idx1 < re.len && idx1 < im.len {
                let u_re = re[idx0];
                let u_im = im[idx0];
                let v_re = re[idx1];
                let v_im = im[idx1];
                let t_re = wr * v_re - wi * v_im;
                let t_im = wr * v_im + wi * v_re;
                re[idx0] = u_re + t_re;
                im[idx0] = u_im + t_im;
                re[idx1] = u_re - t_re;
                im[idx1] = u_im - t_im;
            }
            tw_idx += step;
        }
        base += group_len;
    }
}

// Executes an in-place forward Radix-2 Cooley-Tukey FFT on `re[0..plan.size]` and `im[0..plan.size]`.
// Uses precomputed twiddle tables with zero allocations and zero trigonometric calls.
//
// Example:
//   var plan = FftPlan {};
//   assert(fft_plan_init(plan, 64));
//   var ws = FftWorkspace {};
//   ws.re[0] = 1.0;
//   assert(fft_execute_inplace(plan, ws.re, ws.im));
checkfree fn fft_execute_inplace(plan: const FftPlan&, re: f32[:], im: f32[:]) -> bool {
    let n = plan.size;
    guard n >= FFT_MIN_SIZE && n <= FFT_MAX_SIZE && (n & (n - 1)) == 0 else {
        return false;
    }
    guard plan.log2_size >= FFT_MIN_LOG2 && plan.log2_size <= FFT_MAX_LOG2 && (1 << plan.log2_size) == n else {
        return false;
    }
    guard re.len >= n && im.len >= n else {
        return false;
    }

    fft_bit_reverse(re, im, n);

    var half_len: i64 = 1;
    var step:     i64 = n >> 1;
    for _ in 0..plan.log2_size {
        fft_butterfly_stage(plan, re, im, n, half_len, step);
        half_len <<= 1;
        step >>= 1;
    }
    return true;
}

inline fn fft_bin_to_db(re_val: f32, im_val: f32, norm_denom: f64, prev_db: f32, alpha: f32) -> f32 {
    let re_f64: f64 = re_val as f64;
    let im_f64: f64 = im_val as f64;
    let mag:    f64 = dsp_sqrt(re_f64 * re_f64 + im_f64 * im_f64);
    let norm:   f64 = mag / norm_denom;
    var db: f32 = FFT_DB_FLOOR;
    if norm > DSP_MIN_LIN_EPS {
        let raw_db: f64 = 20.0 * dsp_log10(norm);
        db = clamp(raw_db as f32, FFT_DB_FLOOR, FFT_DB_CEIL);
    }
    if alpha > FFT_ZERO_F32 && dsp_is_finite_f32(prev_db) && prev_db >= FFT_DB_FLOOR {
        let blended: f32 = alpha * prev_db + (FFT_ONE_F32 - alpha) * db;
        return clamp(blended, FFT_DB_FLOOR, FFT_DB_CEIL);
    }
    return db;
}

// Applies Hann windowing to `mono_pcm` (zero-padding if shorter, sanitizing non-finite samples),
// runs the forward in-place FFT, and writes normalized dBFS magnitudes (`[-100.0, 0.0]`) into
// `ws.mag_db[0..plan.size/2 + 1]` with optional exponential temporal smoothing (`[0.0, 0.99]`).
// Returns `(bin_count, true)` on success.
//
// Example:
//   var plan = FftPlan {};
//   var ws = FftWorkspace {};
//   assert(fft_plan_init(plan, 1024));
//   var pcm: f32[1024] = [0.0; 1024];
//   let bins, ok = fft_analyze_pcm(plan, ws, pcm, 0.8);
fn fft_analyze_pcm(
    plan:      const FftPlan&,
    ws:        FftWorkspace&,
    mono_pcm:  const f32[:],
    smoothing: f32 = 0.0,
) -> i64, bool {
    let n = plan.size;
    guard n >= FFT_MIN_SIZE && n <= FFT_MAX_SIZE && (n & (n - 1)) == 0 else {
        return 0, false;
    }
    guard plan.log2_size >= FFT_MIN_LOG2 && plan.log2_size <= FFT_MAX_LOG2 && (1 << plan.log2_size) == n else {
        return 0, false;
    }

    let copy_len = if mono_pcm.len < n { mono_pcm.len } else { n };
    for i in 0..copy_len {
        let sample = dsp_sanitize_f32(mono_pcm[i], -FFT_SAMPLE_LIMIT, FFT_SAMPLE_LIMIT);
        ws.re[i] = sample * plan.hann[i];
        ws.im[i] = FFT_ZERO_F32;
    }
    for i in copy_len..n {
        ws.re[i] = FFT_ZERO_F32;
        ws.im[i] = FFT_ZERO_F32;
    }

    guard fft_execute_inplace(plan, ws.re, ws.im) else {
        return 0, false;
    }

    let half = n >> 1;
    let bin_count = half + 1;
    let ac_scale: f64 = (n as f64) * 0.25;
    let dc_scale: f64 = (n as f64) * 0.5;
    let alpha:    f32 = dsp_sanitize_f32(smoothing, FFT_ZERO_F32, FFT_MAX_SMOOTHING);

    for k in 0..bin_count {
        let scale = if k == 0 || k == half { dc_scale } else { ac_scale };
        ws.mag_db[k] = fft_bin_to_db(ws.re[k], ws.im[k], scale, ws.mag_db[k], alpha);
    }
    return bin_count, true;
}

inline fn fft_ceil_nonneg(x: f64) -> i64 {
    let i: i64 = x as i64;
    return if (i as f64) < x { i + 1 } else { i };
}

// Maps linear FFT magnitude bins (`mag_db[0..N/2 + 1]`) into `out_norm.len` logarithmically
// spaced visual bands over `[min_hz, max_hz]`, normalized to `[0.0, 1.0]` over `[-80 dB, 0 dB]`.
// Takes the peak dB within each band so narrow synth and kick harmonics stay crisp.
//
// Example:
//   var bands: f32[32] = [0.0; 32];
//   assert(fft_bin_log_bands(ws.mag_db[0..513], 48000.0, 20.0, 20000.0, bands));
fn fft_bin_log_bands(
    mag_db:      const f32[:],
    sample_rate: f32,
    min_hz:      f32,
    max_hz:      f32,
    out_norm:    f32[:],
) -> bool {
    let band_count = out_norm.len;
    guard mag_db.len >= 2 && band_count >= 1 && band_count <= FFT_MAX_BANDS else {
        return false;
    }
    guard dsp_is_finite_f32(sample_rate) && sample_rate > FFT_ZERO_F32 else {
        return false;
    }
    guard dsp_is_finite_f32(min_hz) && dsp_is_finite_f32(max_hz) else {
        return false;
    }

    let nyquist:   f64 = (sample_rate as f64) * 0.5;
    let lo_hz:     f64 = min_hz as f64;
    let req_hi_hz: f64 = max_hz as f64;
    let hi_hz:     f64 = if req_hi_hz > nyquist { nyquist } else { req_hi_hz };
    guard lo_hz > 0.0 && hi_hz > lo_hz else {
        return false;
    }

    let half:      i64 = mag_db.len - 1;
    let half_f64:  f64 = half as f64;
    let log_min:   f64 = dsp_log2(lo_hz);
    let log_span:  f64 = dsp_log2(hi_hz) - log_min;
    let inv_bands: f64 = 1.0 / (band_count as f64);
    let db_range:  f32 = FFT_BAND_MAX_DB - FFT_BAND_MIN_DB;

    for b in 0..band_count {
        let t0:       f64 = (b as f64) * inv_bands;
        let t1:       f64 = ((b + 1) as f64) * inv_bands;
        let exact_lo: f64 = dsp_exp2(log_min + log_span * t0) * half_f64 / nyquist;
        let exact_hi: f64 = dsp_exp2(log_min + log_span * t1) * half_f64 / nyquist;

        var bin_lo: i64 = fft_ceil_nonneg(exact_lo);
        var bin_hi: i64 = exact_hi as i64;
        if bin_lo > bin_hi {
            let mid: i64 = (0.5 * (exact_lo + exact_hi) + 0.5) as i64;
            bin_lo = mid;
            bin_hi = mid;
        }
        bin_lo = clamp(bin_lo, 1, half);
        bin_hi = clamp(bin_hi, 1, half);
        if bin_hi < bin_lo {
            bin_hi = bin_lo;
        }

        var peak_db: f32 = FFT_DB_FLOOR;
        for k in bin_lo..bin_hi + 1 {
            let v = mag_db[k];
            if dsp_is_finite_f32(v) && v > peak_db {
                peak_db = v;
            }
        }
        let norm: f32 = (peak_db - FFT_BAND_MIN_DB) / db_range;
        out_norm[b] = clamp(norm, FFT_ZERO_F32, FFT_ONE_F32);
    }
    return true;
}
