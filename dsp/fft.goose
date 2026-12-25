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

// 8-bit reversal table for branchless O(1) FFT bit-reversal permutation.
const FFT_REV8: u8[256] = [
    0x00, 0x80, 0x40, 0xc0, 0x20, 0xa0, 0x60, 0xe0, 0x10, 0x90, 0x50, 0xd0, 0x30, 0xb0, 0x70, 0xf0,
    0x08, 0x88, 0x48, 0xc8, 0x28, 0xa8, 0x68, 0xe8, 0x18, 0x98, 0x58, 0xd8, 0x38, 0xb8, 0x78, 0xf8,
    0x04, 0x84, 0x44, 0xc4, 0x24, 0xa4, 0x64, 0xe4, 0x14, 0x94, 0x54, 0xd4, 0x34, 0xb4, 0x74, 0xf4,
    0x0c, 0x8c, 0x4c, 0xcc, 0x2c, 0xac, 0x6c, 0xec, 0x1c, 0x9c, 0x5c, 0xdc, 0x3c, 0xbc, 0x7c, 0xfc,
    0x02, 0x82, 0x42, 0xc2, 0x22, 0xa2, 0x62, 0xe2, 0x12, 0x92, 0x52, 0xd2, 0x32, 0xb2, 0x72, 0xf2,
    0x0a, 0x8a, 0x4a, 0xca, 0x2a, 0xaa, 0x6a, 0xea, 0x1a, 0x9a, 0x5a, 0xda, 0x3a, 0xba, 0x7a, 0xfa,
    0x06, 0x86, 0x46, 0xc6, 0x26, 0xa6, 0x66, 0xe6, 0x16, 0x96, 0x56, 0xd6, 0x36, 0xb6, 0x76, 0xf6,
    0x0e, 0x8e, 0x4e, 0xce, 0x2e, 0xae, 0x6e, 0xee, 0x1e, 0x9e, 0x5e, 0xde, 0x3e, 0xbe, 0x7e, 0xfe,
    0x01, 0x81, 0x41, 0xc1, 0x21, 0xa1, 0x61, 0xe1, 0x11, 0x91, 0x51, 0xd1, 0x31, 0xb1, 0x71, 0xf1,
    0x09, 0x89, 0x49, 0xc9, 0x29, 0xa9, 0x69, 0xe9, 0x19, 0x99, 0x59, 0xd9, 0x39, 0xb9, 0x79, 0xf9,
    0x05, 0x85, 0x45, 0xc5, 0x25, 0xa5, 0x65, 0xe5, 0x15, 0x95, 0x55, 0xd5, 0x35, 0xb5, 0x75, 0xf5,
    0x0d, 0x8d, 0x4d, 0xcd, 0x2d, 0xad, 0x6d, 0xed, 0x1d, 0x9d, 0x5d, 0xdd, 0x3d, 0xbd, 0x7d, 0xfd,
    0x03, 0x83, 0x43, 0xc3, 0x23, 0xa3, 0x63, 0xe3, 0x13, 0x93, 0x53, 0xd3, 0x33, 0xb3, 0x73, 0xf3,
    0x0b, 0x8b, 0x4b, 0xcb, 0x2b, 0xab, 0x6b, 0xeb, 0x1b, 0x9b, 0x5b, 0xdb, 0x3b, 0xbb, 0x7b, 0xfb,
    0x07, 0x87, 0x47, 0xc7, 0x27, 0xa7, 0x67, 0xe7, 0x17, 0x97, 0x57, 0xd7, 0x37, 0xb7, 0x77, 0xf7,
    0x0f, 0x8f, 0x4f, 0xcf, 0x2f, 0xaf, 0x6f, 0xef, 0x1f, 0x9f, 0x5f, 0xdf, 0x3f, 0xbf, 0x7f, 0xff,
];

inline fn fft_rev16(x: i64, shift: i64) -> i64 {
    let lo: i64 = FFT_REV8[x & 0xff];
    let hi: i64 = FFT_REV8[(x >> 8) & 0xff];
    return ((lo << 8) | hi) >> shift;
}

// Performs in-place bit-reversal permutation on `re[0..n]` and `im[0..n]`.
checkfree fn fft_bit_reverse(re: f32[:], im: f32[:], n: i64) {
    guard n >= 16 && n <= FFT_WIDE_MAX_SIZE && (n & (n - 1)) == 0 else {
        return;
    }
    guard re.len >= n && im.len >= n else {
        return;
    }
    let log2_n = fft_calc_log2_pow2(n);
    guard log2_n >= 4 && log2_n <= 15 else {
        return;
    }
    let shift = 16 - log2_n;
    for i in 1..n {
        let j = fft_rev16(i, shift);
        if i < j && j < n {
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
    guard n > 0 && n <= re.len && n <= im.len else {
        return;
    }
    if half_len == 1 {
        let pairs = n >> 1;
        guard pairs * 2 <= n else { return; }
        for g in 0..pairs {
            let b = g * 2;
            let u_re = re[b];
            let u_im = im[b];
            let v_re = re[b + 1];
            let v_im = im[b + 1];
            re[b] = u_re + v_re;
            im[b] = u_im + v_im;
            re[b + 1] = u_re - v_re;
            im[b + 1] = u_im - v_im;
        }
        return;
    }
    if half_len == 2 {
        let quads = n >> 2;
        guard quads * 4 <= n else { return; }
        for g in 0..quads {
            let b = g * 4;
            let u0r = re[b];
            let u0i = im[b];
            let v0r = re[b + 2];
            let v0i = im[b + 2];
            re[b] = u0r + v0r;
            im[b] = u0i + v0i;
            re[b + 2] = u0r - v0r;
            im[b + 2] = u0i - v0i;

            let u1r = re[b + 1];
            let u1i = im[b + 1];
            let v1r = re[b + 3];
            let v1i = im[b + 3];
            // W_4^1 = (0, -1): t = (v1i, -v1r)
            re[b + 1] = u1r + v1i;
            im[b + 1] = u1i - v1r;
            re[b + 3] = u1r - v1i;
            im[b + 3] = u1i + v1r;
        }
        return;
    }
    guard (tw_cap & (tw_cap - 1)) == 0 else {
        return;
    }
    let tw_mask = tw_cap - 1;
    var base: i64 = 0;
    while base + group_len <= n {
        let mid = base + half_len;
        let end = base + group_len;
        guard base >= 0 && base <= mid && mid <= end && end <= re.len && end <= im.len else {
            break;
        }
        let r0 = re[base..mid];
        let r1 = re[mid..end];
        let i0 = im[base..mid];
        let i1 = im[mid..end];
        guard r0.len >= half_len && r1.len >= half_len && i0.len >= half_len && i1.len >= half_len else {
            break;
        }
        var tw_idx: i64 = 0;
        for k in 0..half_len {
            let tw = tw_idx & tw_mask;
            let wr = tw_re[tw];
            let wi = tw_im[tw];
            let u_re = r0[k];
            let u_im = i0[k];
            let v_re = r1[k];
            let v_im = i1[k];
            let t_re = wr * v_re - wi * v_im;
            let t_im = wr * v_im + wi * v_re;
            r0[k] = u_re + t_re;
            i0[k] = u_im + t_im;
            r1[k] = u_re - t_re;
            i1[k] = u_im - t_im;
            tw_idx += step;
        }
        base = end;
    }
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

// Computes `log2(x)` for `x` in `(2^-47, 1.0]` via unrolled binary range reduction (zero while loops).
inline fn fft_fast_log2_unit(x: f64) -> f64 {
    var m = x;
    var exp: i64 = 0;
    if m < 1.52587890625e-5 { m *= 65536.0; exp -= 16; }
    if m < 1.52587890625e-5 { m *= 65536.0; exp -= 16; }
    if m < 0.00390625 { m *= 256.0; exp -= 8; }
    if m < 0.0625 { m *= 16.0; exp -= 4; }
    if m < 0.25 { m *= 4.0; exp -= 2; }
    if m < 0.5 { m *= 2.0; exp -= 1; }
    if m < DSP_INV_SQRT2 { m *= 2.0; exp -= 1; }
    let u = (m - 1.0) / (m + 1.0);
    let u2 = u * u;
    var p: f64 = 1.0 / 9.0;
    p = p * u2 + (1.0 / 7.0);
    p = p * u2 + (1.0 / 5.0);
    p = p * u2 + (1.0 / 3.0);
    p = p * u2 + 1.0;
    return exp + 2.0 * u * p * DSP_INV_LN2;
}

inline fn fft_mag2_to_db(re_val: f32, im_val: f32, inv_scale_sq: f64) -> f32 {
    let re_f64:  f64 = re_val;
    let im_f64:  f64 = im_val;
    let norm_sq: f64 = (re_f64 * re_f64 + im_f64 * im_f64) * inv_scale_sq;
    if !(norm_sq > 1e-10) {
        return FFT_DB_FLOOR;
    }
    if norm_sq >= 1.0 {
        return FFT_DB_CEIL;
    }
    let raw_db: f64 = (10.0 * DSP_LOG10_2) * fft_fast_log2_unit(norm_sq);
    return clamp(raw_db as f32, FFT_DB_FLOOR, FFT_DB_CEIL);
}

inline fn fft_smooth_db(db: f32, prev_db: f32, alpha: f32, one_minus_alpha: f32) -> f32 {
    if dsp_is_finite_f32(prev_db) && prev_db >= FFT_DB_FLOOR {
        let blended: f32 = alpha * prev_db + one_minus_alpha * db;
        return clamp(blended, FFT_DB_FLOOR, FFT_DB_CEIL);
    }
    return db;
}

inline fn fft_bin_to_db(re_val: f32, im_val: f32, norm_denom: f64, prev_db: f32, alpha: f32) -> f32 {
    guard dsp_is_finite(norm_denom) && norm_denom > 0.0 else {
        return FFT_DB_FLOOR;
    }
    let inv_scale_sq: f64 = 1.0 / (norm_denom * norm_denom);
    let db = fft_mag2_to_db(re_val, im_val, inv_scale_sq);
    if alpha > FFT_ZERO_F32 {
        return fft_smooth_db(db, prev_db, alpha, FFT_ONE_F32 - alpha);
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

checkfree fn fft_pack_windowed_real(
    re:       f32[:],
    im:       f32[:],
    mono_pcm: const f32[:],
    win:      const f32[:],
    n:        i64,
) {
    let half = n >> 1;
    guard n >= 4 && (n & 1) == 0 && half <= re.len && half <= im.len && n <= win.len else {
        return;
    }
    let copy_len = if mono_pcm.len < n { mono_pcm.len } else { n };
    let full_pairs = copy_len >> 1;
    guard copy_len >= 0 && copy_len <= mono_pcm.len && full_pairs <= half && full_pairs * 2 <= n else {
        return;
    }
    for j in 0..full_pairs {
        let idx = j * 2;
        guard idx >= 0 && idx + 1 < copy_len && idx + 1 < win.len else {
            break;
        }
        let s0 = dsp_sanitize_f32(mono_pcm[idx], -FFT_SAMPLE_LIMIT, FFT_SAMPLE_LIMIT);
        let s1 = dsp_sanitize_f32(mono_pcm[idx + 1], -FFT_SAMPLE_LIMIT, FFT_SAMPLE_LIMIT);
        re[j] = s0 * win[idx];
        im[j] = s1 * win[idx + 1];
    }
    var zero_start = full_pairs;
    if (copy_len & 1) != 0 && full_pairs < half {
        let last_idx = full_pairs * 2;
        if last_idx >= 0 && last_idx < copy_len && last_idx < win.len {
            let s0 = dsp_sanitize_f32(mono_pcm[last_idx], -FFT_SAMPLE_LIMIT, FFT_SAMPLE_LIMIT);
            re[full_pairs] = s0 * win[last_idx];
            im[full_pairs] = FFT_ZERO_F32;
            zero_start = full_pairs + 1;
        }
    }
    for j in zero_start..half {
        re[j] = FFT_ZERO_F32;
        im[j] = FFT_ZERO_F32;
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
    guard log2_n >= min_log2 && log2_n <= max_log2 && (1 << log2_n) == n else {
        return 0, false;
    }
    guard win.len >= n && re.len >= n && im.len >= n else {
        return 0, false;
    }
    let half = n >> 1;
    let quarter = half >> 1;
    let bin_count = half + 1;
    guard mag_db.len >= bin_count && tw_re.len >= half && tw_im.len == tw_re.len else {
        return 0, false;
    }

    // Real-input FFT optimization: pack even/odd windowed samples into complex N/2 buffer.
    fft_pack_windowed_real(re, im, mono_pcm, win[0..n], n);
    fft_bit_reverse(re, im, half);

    var half_len: i64 = 1;
    var step:     i64 = half;
    for _ in 0..(log2_n - 1) {
        fft_butterfly_stage_slices(tw_re, tw_im, re, im, half, half_len, step);
        half_len <<= 1;
        step >>= 1;
    }

    let win_gain:    f64 = if use_blackman { FFT_BLACKMAN_A0 } else { 0.5 };
    let dc_scale:    f64 = n * win_gain;
    let ac_scale:    f64 = n * (win_gain * 0.5);
    let inv_dc_sq:   f64 = 1.0 / (dc_scale * dc_scale);
    let inv_ac_sq:   f64 = 1.0 / (ac_scale * ac_scale);
    let alpha:       f32 = dsp_sanitize_f32(smoothing, FFT_ZERO_F32, FFT_MAX_SMOOTHING);
    let one_m_alpha: f32 = FFT_ONE_F32 - alpha;

    // Unpack exact complex bins [0..half] and fuse normalized dBFS conversion.
    let z0r = re[0];
    let z0i = im[0];
    let dc_re = z0r + z0i;
    let ny_re = z0r - z0i;
    re[0] = dc_re;
    im[0] = FFT_ZERO_F32;
    re[half] = ny_re;
    im[half] = FFT_ZERO_F32;

    let q_re = re[quarter];
    let q_im = -im[quarter];
    re[quarter] = q_re;
    im[quarter] = q_im;

    guard quarter > 0 && quarter < half && half < re.len && half < im.len && half < mag_db.len && quarter < tw_re.len else {
        return 0, false;
    }
    if alpha > FFT_ZERO_F32 {
        mag_db[0] = fft_smooth_db(fft_mag2_to_db(dc_re, FFT_ZERO_F32, inv_dc_sq), mag_db[0], alpha, one_m_alpha);
        mag_db[half] = fft_smooth_db(fft_mag2_to_db(ny_re, FFT_ZERO_F32, inv_dc_sq), mag_db[half], alpha, one_m_alpha);
        mag_db[quarter] = fft_smooth_db(fft_mag2_to_db(q_re, q_im, inv_ac_sq), mag_db[quarter], alpha, one_m_alpha);
        for k in 1..quarter {
            let mk = half - k;
            guard mk >= 0 && mk < half else { break; }
            let zkr = re[k];
            let zki = im[k];
            let zmkr = re[mk];
            let zmki = im[mk];
            let ar = 0.5 * (zkr + zmkr);
            let ai = 0.5 * (zki - zmki);
            let br = 0.5 * (zki + zmki);
            let bi = 0.5 * (zmkr - zkr);
            let wr = tw_re[k];
            let wi = tw_im[k];
            let tr = wr * br - wi * bi;
            let ti = wr * bi + wi * br;
            let xkr = ar + tr;
            let xki = ai + ti;
            let xmkr = ar - tr;
            let xmki = ti - ai;
            re[k] = xkr;
            im[k] = xki;
            re[mk] = xmkr;
            im[mk] = xmki;
            mag_db[k] = fft_smooth_db(fft_mag2_to_db(xkr, xki, inv_ac_sq), mag_db[k], alpha, one_m_alpha);
            mag_db[mk] = fft_smooth_db(fft_mag2_to_db(xmkr, xmki, inv_ac_sq), mag_db[mk], alpha, one_m_alpha);
        }
    } else {
        mag_db[0] = fft_mag2_to_db(dc_re, FFT_ZERO_F32, inv_dc_sq);
        mag_db[half] = fft_mag2_to_db(ny_re, FFT_ZERO_F32, inv_dc_sq);
        mag_db[quarter] = fft_mag2_to_db(q_re, q_im, inv_ac_sq);
        for k in 1..quarter {
            let mk = half - k;
            guard mk >= 0 && mk < half else { break; }
            let zkr = re[k];
            let zki = im[k];
            let zmkr = re[mk];
            let zmki = im[mk];
            let ar = 0.5 * (zkr + zmkr);
            let ai = 0.5 * (zki - zmki);
            let br = 0.5 * (zki + zmki);
            let bi = 0.5 * (zmkr - zkr);
            let wr = tw_re[k];
            let wi = tw_im[k];
            let tr = wr * br - wi * bi;
            let ti = wr * bi + wi * br;
            let xkr = ar + tr;
            let xki = ai + ti;
            let xmkr = ar - tr;
            let xmki = ti - ai;
            re[k] = xkr;
            im[k] = xki;
            re[mk] = xmkr;
            im[mk] = xmki;
            mag_db[k] = fft_mag2_to_db(xkr, xki, inv_ac_sq);
            mag_db[mk] = fft_mag2_to_db(xmkr, xmki, inv_ac_sq);
        }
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
