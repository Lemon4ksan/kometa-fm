// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation in-place Radix-2 Cooley-Tukey FFT, Hann/Blackman windowing,
// Web Audio byte conversion helpers, and log-spaced spectrum band analyzer with temporal smoothing.
namespace kometa_dsp;

import std;
import .math;

// Supported FFT power-of-two size range (`[64, 2048]`) so `FftPlan` and `FftWorkspace`
// remain stack-safe plain structs embeddable in caller pools without `root struct` nesting limits.
const FFT_MIN_SIZE:  i64 = 64;
const FFT_MAX_SIZE:  i64 = 2048;
const FFT_MAX_HALF:  i64 = 1024;
const FFT_MAX_BANDS: i64 = 128;

const FFT_MIN_LOG2: i64 = 6;
const FFT_MAX_LOG2: i64 = 11;

// Full Web Audio AnalyserNode FFT size range (`[32, 32768]`) for root-owned wide analyzers.
const FFT_WIDE_MIN_SIZE: i64 = 32;
const FFT_WIDE_MAX_SIZE: i64 = 32768;
const FFT_WIDE_MAX_HALF: i64 = 16384;
const FFT_WIDE_MIN_LOG2: i64 = 5;
const FFT_WIDE_MAX_LOG2: i64 = 15;
const FFT_ZERO_F32:      f32 = 0.0;
const FFT_ONE_F32:       f32 = 1.0;
const FFT_DB_FLOOR:      f32 = -100.0;
const FFT_DB_CEIL:       f32 = 0.0;
const FFT_BAND_MIN_DB:   f32 = -80.0;
const FFT_BAND_MAX_DB:   f32 = 0.0;
const FFT_MAX_SMOOTHING: f32 = 0.99;
const FFT_SAMPLE_LIMIT:  f32 = 1000.0;

// Web Audio AnalyserNode Blackman window coefficients (`alpha = 0.16`).
const FFT_BLACKMAN_A0: f64 = 0.42;
const FFT_BLACKMAN_A1: f64 = 0.5;
const FFT_BLACKMAN_A2: f64 = 0.08;

// Supported analysis window functions for `FftPlan`.
enum FftWindowKind {
    Hann,
    Blackman,
}

struct FftPlan {
    size:        i64           = 0,
    log2_size:   i64           = 0,
    window_kind: FftWindowKind = FftWindowKind.Hann,
    hann:        f32[2048]     = [0.0; 2048],
    blackman:    f32[2048]     = [0.0; 2048],
    twiddle_re:  f32[1024]     = [0.0; 1024],
    twiddle_im:  f32[1024]     = [0.0; 1024],
}

struct FftWorkspace {
    re:     f32[2048] = [0.0; 2048],
    im:     f32[2048] = [0.0; 2048],
    mag_db: f32[1025] = [-120.0; 1025],
}

// Root-owned wide FFT plan covering Web Audio `AnalyserNode` sizes `[32, 32768]`
// with zero data stacks (`0 data stacks + 0 global stacks`). Pass by `FftWidePlan&`.
root struct FftWidePlan {
    size:        i64           = 0,
    log2_size:   i64           = 0,
    window_kind: FftWindowKind = FftWindowKind.Hann,
    initialized: bool          = false,
    window:      f32[32768]    = [0.0; 32768],
    twiddle_re:  f32[16384]    = [0.0; 16384],
    twiddle_im:  f32[16384]    = [0.0; 16384],
}

// Root-owned wide FFT workspace paired with `FftWidePlan` (`[32, 32768]`).
root struct FftWideWorkspace {
    re:     f32[32768] = [0.0; 32768],
    im:     f32[32768] = [0.0; 32768],
    mag_db: f32[16385] = [-120.0; 16385],
}

inline fn fft_calc_log2_pow2(size: i64) -> i64 {
    var log2_n: i64 = 0;
    var tmp = size;
    while tmp > 1 {
        tmp >>= 1;
        log2_n += 1;
    }
    return log2_n;
}

checkfree fn fft_fill_hann_window(dst: f32[:], size: i64) {
    guard size >= 2 && size <= dst.len && (size & 1) == 0 else {
        return;
    }
    let denom: f64 = size - 1;
    let half = size >> 1;
    for i in 0..half {
        let phase: f64 = DSP_TAU * i / denom;
        let v:     f32 = (0.5 * (1.0 - dsp_cos(phase))) as f32;
        dst[i] = v;
        let mirror = size - 1 - i;
        if mirror >= 0 && mirror < dst.len {
            dst[mirror] = v;
        }
    }
    for i in size..dst.len {
        dst[i] = FFT_ZERO_F32;
    }
}

checkfree fn fft_fill_blackman_window(dst: f32[:], size: i64) {
    guard size >= 2 && size <= dst.len && (size & 1) == 0 else {
        return;
    }
    let n_f64: f64 = size;
    let half = size >> 1;
    dst[0] = FFT_ZERO_F32;
    if half > 0 && half < dst.len {
        dst[half] = FFT_ONE_F32;
    }
    for i in 1..half {
        let phase: f64 = DSP_TAU * i / n_f64;
        let cb:    f64 = dsp_cos(phase);
        let c2b:   f64 = 2.0 * cb * cb - 1.0;
        let bw:    f64 = FFT_BLACKMAN_A0 - FFT_BLACKMAN_A1 * cb + FFT_BLACKMAN_A2 * c2b;
        let v:     f32 = (if bw > 0.0 { bw } else { 0.0 }) as f32;
        dst[i] = v;
        let mirror = size - i;
        if mirror >= 0 && mirror < dst.len {
            dst[mirror] = v;
        }
    }
    for i in size..dst.len {
        dst[i] = FFT_ZERO_F32;
    }
}

checkfree fn fft_fill_twiddles(tw_re: f32[:], tw_im: f32[:], size: i64) {
    let half = size >> 1;
    let quarter = half >> 1;
    guard size >= 4 && half > 0 && half <= tw_re.len && tw_im.len == tw_re.len else {
        return;
    }
    let n_f64: f64 = size;
    tw_re[0] = FFT_ONE_F32;
    tw_im[0] = FFT_ZERO_F32;
    if quarter >= 0 && quarter < tw_re.len {
        tw_re[quarter] = FFT_ZERO_F32;
        tw_im[quarter] = -FFT_ONE_F32;
    }
    for k in 1..quarter {
        let angle: f64 = -DSP_TAU * k / n_f64;
        let c:     f32 = dsp_cos(angle) as f32;
        let s:     f32 = dsp_sin(angle) as f32;
        if k < tw_re.len {
            tw_re[k] = c;
            tw_im[k] = s;
        }
        let mirror = half - k;
        if mirror >= 0 && mirror < tw_re.len {
            tw_re[mirror] = -c;
            tw_im[mirror] = s;
        }
    }
    for k in half..tw_re.len {
        tw_re[k] = FFT_ZERO_F32;
        tw_im[k] = FFT_ZERO_F32;
    }
}

// Initializes an in-place Radix-2 FFT plan for `size` (power of two in `[64, 2048]`)
// and selects the default analysis window (`Hann` or Web Audio `Blackman`).
// Precomputes Hann, Blackman, and twiddle tables using freestanding math so per-frame
// transforms execute with zero trigonometric calls.
//
// Example:
//   var plan = FftPlan {};
//   assert(plan.init(1024));
//   assert(plan.init(2048, FftWindowKind.Blackman));
fn init(plan: FftPlan&, size: i64, window: FftWindowKind = FftWindowKind.Hann) -> bool {
    guard size >= FFT_MIN_SIZE && size <= FFT_MAX_SIZE && (size & (size - 1)) == 0 else {
        plan.size = 0;
        plan.log2_size = 0;
        plan.window_kind = window;
        return false;
    }

    plan.size = size;
    plan.log2_size = fft_calc_log2_pow2(size);
    plan.window_kind = window;

    fft_fill_hann_window(plan.hann, size);
    fft_fill_blackman_window(plan.blackman, size);
    fft_fill_twiddles(plan.twiddle_re, plan.twiddle_im, size);
    return true;
}

// Initializes a wide in-place Radix-2 FFT plan for `size` (power of two in `[32, 32768]`)
// and selects the analysis window (`Hann` or Web Audio `Blackman`).
//
// Example:
//   var plan = FftWidePlan {};
//   assert(plan.init(32768, FftWindowKind.Blackman));
fn init(plan: FftWidePlan&, size: i64, window: FftWindowKind = FftWindowKind.Hann) -> bool {
    guard size >= FFT_WIDE_MIN_SIZE && size <= FFT_WIDE_MAX_SIZE && (size & (size - 1)) == 0 else {
        plan.size = 0;
        plan.log2_size = 0;
        plan.window_kind = window;
        plan.initialized = false;
        return false;
    }

    if plan.initialized && plan.size == size && plan.window_kind == window {
        return true;
    }

    let same_size = plan.initialized && plan.size == size;
    plan.size = size;
    plan.log2_size = fft_calc_log2_pow2(size);
    plan.window_kind = window;

    if window == FftWindowKind.Blackman {
        fft_fill_blackman_window(plan.window, size);
    } else {
        fft_fill_hann_window(plan.window, size);
    }
    if !same_size {
        fft_fill_twiddles(plan.twiddle_re, plan.twiddle_im, size);
    }
    plan.initialized = true;
    return true;
}

// Resets a wide FFT workspace to zero time-domain samples and `-120 dB` magnitude history.
fn reset(ws: FftWideWorkspace&) {
    for &x in ws.re {
        x = FFT_ZERO_F32;
    }
    for &x in ws.im {
        x = FFT_ZERO_F32;
    }
    for &x in ws.mag_db {
        x = -120.0;
    }
}

// Performs in-place bit-reversal permutation on `re[0..n]` and `im[0..n]`.
checkfree fn fft_bit_reverse(re: f32[:], im: f32[:], n: i64) {
    guard n >= FFT_WIDE_MIN_SIZE && n <= FFT_WIDE_MAX_SIZE && (n & (n - 1)) == 0 else {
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

// Executes one Radix-2 Cooley-Tukey decimation-in-time butterfly stage over raw slices.
checkfree fn fft_butterfly_stage_slices(
    tw_re:    const f32[:],
    tw_im:    const f32[:],
    re:       f32[:],
    im:       f32[:],
    n:        i64,
    half_len: i64,
    step:     i64,
) {
    let group_len = half_len << 1;
    let tw_cap = tw_re.len;
    guard tw_cap > 0 && tw_im.len == tw_cap && half_len > 0 && group_len > 0 && group_len <= n && step > 0 else {
        return;
    }
    var base: i64 = 0;
    while base + group_len <= n {
        var tw_idx: i64 = 0;
        for k in 0..half_len {
            let idx0 = base + k;
            let idx1 = idx0 + half_len;
            let tw = tw_idx % tw_cap;
            let wr = tw_re[tw];
            let wi = tw_im[tw];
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

// Executes one Radix-2 Cooley-Tukey decimation-in-time butterfly stage.
checkfree fn fft_butterfly_stage(
    plan:     const FftPlan&,
    re:       f32[:],
    im:       f32[:],
    n:        i64,
    half_len: i64,
    step:     i64,
) {
    fft_butterfly_stage_slices(plan.twiddle_re[..], plan.twiddle_im[..], re, im, n, half_len, step);
}

checkfree fn fft_execute_slices(
    re:       f32[:],
    im:       f32[:],
    tw_re:    const f32[:],
    tw_im:    const f32[:],
    n:        i64,
    log2_n:   i64,
    min_size: i64,
    max_size: i64,
    min_log2: i64,
    max_log2: i64,
) -> bool {
    guard n >= min_size && n <= max_size && (n & (n - 1)) == 0 else {
        return false;
    }
    guard log2_n >= min_log2 && log2_n <= max_log2 && (1 << log2_n) == n else {
        return false;
    }
    guard re.len >= n && im.len >= n else {
        return false;
    }

    fft_bit_reverse(re, im, n);

    var half_len: i64 = 1;
    var step:     i64 = n >> 1;
    for _ in 0..log2_n {
        fft_butterfly_stage_slices(tw_re, tw_im, re, im, n, half_len, step);
        half_len <<= 1;
        step >>= 1;
    }
    return true;
}

// Executes an in-place forward Radix-2 Cooley-Tukey FFT on `re[0..plan.size]` and `im[0..plan.size]`.
// Uses precomputed twiddle tables with zero allocations and zero trigonometric calls.
//
// Example:
//   var plan = FftPlan {};
//   assert(plan.init(64));
//   var ws = FftWorkspace {};
//   ws.re[0] = 1.0;
//   assert(plan.execute_inplace(ws.re, ws.im));
checkfree fn execute_inplace(plan: const FftPlan&, re: f32[:], im: f32[:]) -> bool {
    return fft_execute_slices(
        re,
        im,
        plan.twiddle_re[..],
        plan.twiddle_im[..],
        plan.size,
        plan.log2_size,
        FFT_MIN_SIZE,
        FFT_MAX_SIZE,
        FFT_MIN_LOG2,
        FFT_MAX_LOG2,
    );
}

// Executes an in-place forward Radix-2 Cooley-Tukey FFT for `FftWidePlan` (`[32, 32768]`).
//
// Example:
//   var plan = FftWidePlan {};
//   assert(plan.init(4096));
//   var ws = FftWideWorkspace {};
//   ws.re[0] = 1.0;
//   assert(plan.execute_inplace(ws.re, ws.im));
checkfree fn execute_inplace(plan: const FftWidePlan&, re: f32[:], im: f32[:]) -> bool {
    guard plan.initialized else {
        return false;
    }
    return fft_execute_slices(
        re,
        im,
        plan.twiddle_re[..],
        plan.twiddle_im[..],
        plan.size,
        plan.log2_size,
        FFT_WIDE_MIN_SIZE,
        FFT_WIDE_MAX_SIZE,
        FFT_WIDE_MIN_LOG2,
        FFT_WIDE_MAX_LOG2,
    );
}

inline fn fft_bin_to_db(re_val: f32, im_val: f32, norm_denom: f64, prev_db: f32, alpha: f32) -> f32 {
    let re_f64: f64 = re_val;
    let im_f64: f64 = im_val;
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

checkfree fn fft_fill_windowed(
    re:       f32[:],
    im:       f32[:],
    mono_pcm: const f32[:],
    win:      const f32[:],
    n:        i64,
) {
    guard n > 0 && n <= re.len && n <= im.len && n <= win.len else {
        return;
    }
    let copy_len = if mono_pcm.len < n { mono_pcm.len } else { n };
    guard copy_len >= 0 && copy_len <= mono_pcm.len && copy_len <= n else {
        return;
    }
    for i in 0..copy_len {
        let sample = dsp_sanitize_f32(mono_pcm[i], -FFT_SAMPLE_LIMIT, FFT_SAMPLE_LIMIT);
        re[i] = sample * win[i];
        im[i] = FFT_ZERO_F32;
    }
    for i in copy_len..n {
        re[i] = FFT_ZERO_F32;
        im[i] = FFT_ZERO_F32;
    }
}

fn fft_analyze_slices(
    re:           f32[:],
    im:           f32[:],
    mag_db:       f32[:],
    tw_re:        const f32[:],
    tw_im:        const f32[:],
    win:          const f32[:],
    n:            i64,
    log2_n:       i64,
    min_size:     i64,
    max_size:     i64,
    min_log2:     i64,
    max_log2:     i64,
    use_blackman: bool,
    mono_pcm:     const f32[:],
    smoothing:    f32,
) -> i64, bool {
    guard n >= min_size && n <= max_size && (n & (n - 1)) == 0 else {
        return 0, false;
    }
    guard win.len >= n && re.len >= n && im.len >= n else {
        return 0, false;
    }
    let half = n >> 1;
    let bin_count = half + 1;
    guard mag_db.len >= bin_count else {
        return 0, false;
    }

    fft_fill_windowed(re, im, mono_pcm, win[0..n], n);
    guard fft_execute_slices(re, im, tw_re, tw_im, n, log2_n, min_size, max_size, min_log2, max_log2) else {
        return 0, false;
    }

    let win_gain: f64 = if use_blackman { FFT_BLACKMAN_A0 } else { 0.5 };
    let dc_scale: f64 = n * win_gain;
    let ac_scale: f64 = n * (win_gain * 0.5);
    let alpha:    f32 = dsp_sanitize_f32(smoothing, FFT_ZERO_F32, FFT_MAX_SMOOTHING);

    for k in 0..bin_count {
        let scale = if k == 0 || k == half { dc_scale } else { ac_scale };
        mag_db[k] = fft_bin_to_db(re[k], im[k], scale, mag_db[k], alpha);
    }
    return bin_count, true;
}

// Applies `plan.window_kind` windowing (`Hann` or Web Audio `Blackman`) to `mono_pcm`
// (zero-padding if shorter, sanitizing non-finite samples), runs the forward in-place FFT,
// and writes normalized dBFS magnitudes (`[-100.0, 0.0]`) into `ws.mag_db[0..plan.size/2 + 1]`
// with optional exponential temporal smoothing (`[0.0, 0.99]`).
// Returns `(bin_count, true)` on success.
//
// Example:
//   var plan = FftPlan {};
//   var ws = FftWorkspace {};
//   assert(plan.init(1024));
//   var pcm: f32[1024] = [0.0; 1024];
//   let bins, ok = plan.analyze_pcm(ws, pcm, 0.8);
fn analyze_pcm(
    plan:      const FftPlan&,
    ws:        FftWorkspace&,
    mono_pcm:  const f32[:],
    smoothing: f32 = 0.0,
) -> i64, bool {
    let use_blackman = plan.window_kind == FftWindowKind.Blackman;
    let win = if use_blackman { plan.blackman[..] } else { plan.hann[..] };
    return fft_analyze_slices(
        ws.re[..],
        ws.im[..],
        ws.mag_db[..],
        plan.twiddle_re[..],
        plan.twiddle_im[..],
        win,
        plan.size,
        plan.log2_size,
        FFT_MIN_SIZE,
        FFT_MAX_SIZE,
        FFT_MIN_LOG2,
        FFT_MAX_LOG2,
        use_blackman,
        mono_pcm,
        smoothing,
    );
}

// Applies `plan.window_kind` windowing (`Hann` or Web Audio `Blackman`) to `mono_pcm`
// across wide FFT sizes `[32, 32768]` and writes normalized dBFS magnitudes (`[-100.0, 0.0]`)
// into `ws.mag_db[0..plan.size/2 + 1]` with optional temporal smoothing (`[0.0, 0.99]`).
//
// Example:
//   var plan = FftWidePlan {};
//   var ws = FftWideWorkspace {};
//   assert(plan.init(4096, FftWindowKind.Blackman));
//   var pcm: f32[4096] = [0.0; 4096];
//   let bins, ok = plan.analyze_pcm(ws, pcm, 0.8);
fn analyze_pcm(
    plan:      const FftWidePlan&,
    ws:        FftWideWorkspace&,
    mono_pcm:  const f32[:],
    smoothing: f32 = 0.0,
) -> i64, bool {
    guard plan.initialized else {
        return 0, false;
    }
    let use_blackman = plan.window_kind == FftWindowKind.Blackman;
    return fft_analyze_slices(
        ws.re[..],
        ws.im[..],
        ws.mag_db[..],
        plan.twiddle_re[..],
        plan.twiddle_im[..],
        plan.window[..],
        plan.size,
        plan.log2_size,
        FFT_WIDE_MIN_SIZE,
        FFT_WIDE_MAX_SIZE,
        FFT_WIDE_MIN_LOG2,
        FFT_WIDE_MAX_LOG2,
        use_blackman,
        mono_pcm,
        smoothing,
    );
}

// Converts frequency-bin magnitudes in dB (`mag_db`) to Web Audio `Uint8Array` bytes `[0..255]`,
// linearly mapping `[min_db, max_db]` via `clamp(floor(255 * (db - min_db) / (max_db - min_db)), 0, 255)`.
// Processes `min(mag_db.len, out_bytes.len)` bins; returns `false` when `min_db >= max_db` or empty.
//
// Example:
//   var bytes: u8[512] = [0; 512];
//   assert(fft_byte_frequency_data(ws.mag_db[0..512], -100.0, -30.0, bytes));
checkfree fn fft_byte_frequency_data(
    mag_db:    const f32[:],
    min_db:    f32,
    max_db:    f32,
    out_bytes: u8[:],
) -> bool {
    guard dsp_is_finite_f32(min_db) && dsp_is_finite_f32(max_db) && min_db < max_db else {
        return false;
    }
    let count = if mag_db.len < out_bytes.len { mag_db.len } else { out_bytes.len };
    guard count > 0 && count <= mag_db.len && count <= out_bytes.len else {
        return false;
    }

    let min_f64:  f64 = min_db;
    let max_f64:  f64 = max_db;
    let inv_span: f64 = 255.0 / (max_f64 - min_f64);
    guard dsp_is_finite(inv_span) && inv_span > 0.0 else {
        return false;
    }
    for i in 0..count {
        let db = mag_db[i];
        if !dsp_is_finite_f32(db) {
            out_bytes[i] = if db > max_db { 255 } else { 0 };
        } else if db <= min_db {
            out_bytes[i] = 0;
        } else if db >= max_db {
            out_bytes[i] = 255;
        } else {
            let db_f64: f64 = db;
            let scaled: f64 = (db_f64 - min_f64) * inv_span;
            out_bytes[i] = clamp(scaled as! i64, 0, 255) as u8;
        }
    }
    return true;
}

// Converts time-domain `f32` PCM samples to Web Audio `Uint8Array` bytes `[0..255]` via
// `clamp(floor((x + 1.0) * 128.0), 0, 255)`, mapping `0.0` and non-finite inputs to `128`.
// If `pcm.len < out_bytes.len`, remaining bytes are filled with `128`.
//
// Example:
//   var wave: u8[1024] = [128; 1024];
//   assert(fft_byte_time_domain_data(pcm, wave));
checkfree fn fft_byte_time_domain_data(
    pcm:       const f32[:],
    out_bytes: u8[:],
) -> bool {
    guard pcm.len > 0 && out_bytes.len > 0 else {
        return false;
    }
    let count = if pcm.len < out_bytes.len { pcm.len } else { out_bytes.len };
    guard count > 0 && count <= pcm.len && count <= out_bytes.len else {
        return false;
    }
    for i in 0..count {
        let x = pcm[i];
        if !dsp_is_finite_f32(x) {
            out_bytes[i] = 128;
        } else {
            let scaled: f64 = ((x as f64) + 1.0) * 128.0;
            if scaled <= 0.0 {
                out_bytes[i] = 0;
            } else if scaled >= 255.0 {
                out_bytes[i] = 255;
            } else {
                out_bytes[i] = (scaled as! i64) as u8;
            }
        }
    }
    for i in count..out_bytes.len {
        out_bytes[i] = 128;
    }
    return true;
}

inline fn fft_ceil_nonneg(x: f64) -> i64 {
    let i: i64 = x as! i64;
    return if i < x { i + 1 } else { i };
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
    let lo_hz:     f64 = min_hz;
    let req_hi_hz: f64 = max_hz;
    let hi_hz:     f64 = if req_hi_hz > nyquist { nyquist } else { req_hi_hz };
    guard lo_hz > 0.0 && hi_hz > lo_hz else {
        return false;
    }

    let half:      i64 = mag_db.len - 1;
    let half_f64:  f64 = half;
    let log_min:   f64 = dsp_log2(lo_hz);
    let log_span:  f64 = dsp_log2(hi_hz) - log_min;
    let inv_bands: f64 = 1.0 / band_count;
    let db_range:  f32 = FFT_BAND_MAX_DB - FFT_BAND_MIN_DB;

    for b in 0..band_count {
        let t0:       f64 = b * inv_bands;
        let t1:       f64 = (b + 1) * inv_bands;
        let exact_lo: f64 = dsp_exp2(log_min + log_span * t0) * half_f64 / nyquist;
        let exact_hi: f64 = dsp_exp2(log_min + log_span * t1) * half_f64 / nyquist;

        var bin_lo: i64 = fft_ceil_nonneg(exact_lo);
        var bin_hi: i64 = exact_hi as! i64;
        if bin_lo > bin_hi {
            let mid: i64 = (0.5 * (exact_lo + exact_hi) + 0.5) as! i64;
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
