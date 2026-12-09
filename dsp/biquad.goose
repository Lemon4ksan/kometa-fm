// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Direct Form II Transposed 2nd-order IIR biquad filter (`f64` internal state,
// `f32` audio I/O) with RBJ Audio EQ Cookbook coefficient design and ITU-R BS.1770-4
// K-weighting presets.
namespace kometa_dsp;

import std;
import .math;

// State magnitude threshold below which DF-II-T delay registers are flushed to zero.
const BIQUAD_DENORMAL_EPS: f64 = 1e-24;
const BIQUAD_MIN_A0_EPS:   f64 = 1e-18;
const BIQUAD_MIN_DEN2_EPS: f64 = 1e-24;
const BIQUAD_MIN_GAIN_DB:  f64 = -120.0;
const BIQUAD_MAX_GAIN_DB:  f64 = 120.0;

// Range-reduction constants for pure-Goose `atan2` (`tan(PI/12) = 2 - sqrt(3)`).
const BIQUAD_TAN_PI_12: f64 = 0.26794919243112270647;
const BIQUAD_SQRT3:     f64 = 1.73205080756887729353;
const BIQUAD_PI_6:      f64 = 0.52359877559829887308;

// ITU-R BS.1770-4 reference sample rate and analog prototype parameters for K-weighting.
const BIQUAD_ITU_REF_SR:     f64 = 48000.0;
const BIQUAD_ITU_PRE_F0:     f64 = 1681.974450955533;
const BIQUAD_ITU_PRE_G_DB:   f64 = 3.999843853973347;
const BIQUAD_ITU_PRE_Q:      f64 = 0.7071752369554196;
const BIQUAD_ITU_PRE_VB_EXP: f64 = 0.4996667741545416;
const BIQUAD_ITU_RLB_F0:     f64 = 38.13547087602444;
const BIQUAD_ITU_RLB_Q:      f64 = 0.5003270373238773;

// Supported RBJ Audio EQ Cookbook second-order filter topologies.
enum BiquadKind {
    Lowpass,
    Highpass,
    Bandpass,
    LowShelf,
    HighShelf,
    Peaking,
    Notch,
    Allpass,
}

// Normalized second-order IIR coefficients (`a0 = 1.0`).
// The default value is a transparent unity passthrough (`y[n] = x[n]`).
struct BiquadCoeffs {
    b0: f64 = 1.0,
    b1: f64 = 0.0,
    b2: f64 = 0.0,
    a1: f64 = 0.0,
    a2: f64 = 0.0,
}

// Double-precision Direct Form II Transposed delay state for one audio channel.
struct BiquadState {
    z1: f64 = 0.0,
    z2: f64 = 0.0,
}

// Shared-coefficient stereo biquad filter with independent left and right channel states.
struct BiquadStereo {
    coeffs: BiquadCoeffs = BiquadCoeffs { .. },
    left:   BiquadState  = BiquadState { .. },
    right:  BiquadState  = BiquadState { .. },
}

// Normalizes raw unnormalized biquad coefficients by `a0`, rejecting degenerate or non-finite values.
fn biquad_normalize(b0: f64, b1: f64, b2: f64, a0: f64, a1: f64, a2: f64) -> BiquadCoeffs, bool {
    guard dsp_is_finite(a0) else {
        return BiquadCoeffs { .. }, false;
    }
    let abs_a0 = if a0 < 0.0 { -a0 } else { a0 };
    guard abs_a0 > BIQUAD_MIN_A0_EPS else {
        return BiquadCoeffs { .. }, false;
    }
    let inv_a0 = 1.0 / a0;
    let out = BiquadCoeffs {
        b0: b0 * inv_a0,
        b1: b1 * inv_a0,
        b2: b2 * inv_a0,
        a1: a1 * inv_a0,
        a2: a2 * inv_a0,
    };
    let finite = dsp_is_finite(out.b0)
        && dsp_is_finite(out.b1)
        && dsp_is_finite(out.b2)
        && dsp_is_finite(out.a1)
        && dsp_is_finite(out.a2);
    guard finite else {
        return BiquadCoeffs { .. }, false;
    }
    return out, true;
}

// Computes normalized RBJ low-shelf coefficients from precomputed trig and linear gain terms.
fn biquad_design_low_shelf(cos_w0: f64, alpha: f64, a_lin: f64) -> BiquadCoeffs, bool {
    let ap1 = a_lin + 1.0;
    let am1 = a_lin - 1.0;
    let beta = 2.0 * dsp_sqrt(a_lin) * alpha;
    let b0 = a_lin * (ap1 - am1 * cos_w0 + beta);
    let b1 = 2.0 * a_lin * (am1 - ap1 * cos_w0);
    let b2 = a_lin * (ap1 - am1 * cos_w0 - beta);
    let a0 = ap1 + am1 * cos_w0 + beta;
    let a1 = -2.0 * (am1 + ap1 * cos_w0);
    let a2 = ap1 + am1 * cos_w0 - beta;
    return biquad_normalize(b0, b1, b2, a0, a1, a2);
}

// Computes normalized RBJ high-shelf coefficients from precomputed trig and linear gain terms.
fn biquad_design_high_shelf(cos_w0: f64, alpha: f64, a_lin: f64) -> BiquadCoeffs, bool {
    let ap1 = a_lin + 1.0;
    let am1 = a_lin - 1.0;
    let beta = 2.0 * dsp_sqrt(a_lin) * alpha;
    let b0 = a_lin * (ap1 + am1 * cos_w0 + beta);
    let b1 = -2.0 * a_lin * (am1 + ap1 * cos_w0);
    let b2 = a_lin * (ap1 + am1 * cos_w0 - beta);
    let a0 = ap1 - am1 * cos_w0 + beta;
    let a1 = 2.0 * (am1 - ap1 * cos_w0);
    let a2 = ap1 - am1 * cos_w0 - beta;
    return biquad_normalize(b0, b1, b2, a0, a1, a2);
}

// Designs normalized RBJ Audio EQ Cookbook second-order filter coefficients.
//
// Validates `sample_rate > 0`, `0 < freq_hz < 0.5 * sample_rate`, and `q > 0`.
// Returns `(identity_passthrough, false)` on invalid or non-finite parameters.
// `gain_db` is used by `Peaking`, `LowShelf`, and `HighShelf` and clamped to `[-120, 120]` dB.
//
// Example:
//     let c, ok = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Peaking, 48000.0, 1000.0, 1.0, 6.0);
//     assert(ok);
fn biquad_design(kind: BiquadKind, sample_rate: f64, freq_hz: f64, q: f64, gain_db: f64 = 0.0) -> BiquadCoeffs, bool {
    let params_finite = dsp_is_finite(sample_rate)
        && dsp_is_finite(freq_hz)
        && dsp_is_finite(q)
        && dsp_is_finite(gain_db);
    guard params_finite else {
        return BiquadCoeffs { .. }, false;
    }
    guard sample_rate > 0.0 && freq_hz > 0.0 && freq_hz < 0.5 * sample_rate && q > 0.0 else {
        return BiquadCoeffs { .. }, false;
    }

    let w0 = DSP_TAU * freq_hz / sample_rate;
    let cos_w0 = dsp_cos(w0);
    let sin_w0 = dsp_sin(w0);
    let alpha = sin_w0 / (2.0 * q);
    let clamped_gain = clamp(gain_db, BIQUAD_MIN_GAIN_DB, BIQUAD_MAX_GAIN_DB);
    let a_lin = dsp_pow10(clamped_gain * 0.025);

    match kind {
        Lowpass => {
            let one_minus_cos = 1.0 - cos_w0;
            return biquad_normalize(
                one_minus_cos * 0.5,
                one_minus_cos,
                one_minus_cos * 0.5,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            );
        },
        Highpass => {
            let one_plus_cos = 1.0 + cos_w0;
            return biquad_normalize(
                one_plus_cos * 0.5,
                -one_plus_cos,
                one_plus_cos * 0.5,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            );
        },
        Bandpass => {
            return biquad_normalize(
                alpha,
                0.0,
                -alpha,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            );
        },
        LowShelf => {
            return biquad_design_low_shelf(cos_w0, alpha, a_lin);
        },
        HighShelf => {
            return biquad_design_high_shelf(cos_w0, alpha, a_lin);
        },
        Peaking => {
            let alpha_mul = alpha * a_lin;
            let alpha_div = alpha / a_lin;
            return biquad_normalize(
                1.0 + alpha_mul,
                -2.0 * cos_w0,
                1.0 - alpha_mul,
                1.0 + alpha_div,
                -2.0 * cos_w0,
                1.0 - alpha_div,
            );
        },
        Notch => {
            return biquad_normalize(
                1.0,
                -2.0 * cos_w0,
                1.0,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            );
        },
        Allpass => {
            return biquad_normalize(
                1.0 - alpha,
                -2.0 * cos_w0,
                1.0 + alpha,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            );
        },
    }
}

// Designs the ITU-R BS.1770-4 Stage 1 K-weighting high-shelf pre-filter (+4 dB acoustic head model).
//
// Returns the exact ITU-R BS.1770-4 table coefficients at `48000.0` Hz and derives exact
// bilinear-transform coefficients for any other valid sample rate (`sample_rate > 2 * 1681.974 Hz`).
//
// Example:
//     let pre, ok = kometa_dsp::biquad_itu_k_pre(48000.0);
//     assert(ok);
fn biquad_itu_k_pre(sample_rate: f64) -> BiquadCoeffs, bool {
    guard dsp_is_finite(sample_rate) && sample_rate > 2.0 * BIQUAD_ITU_PRE_F0 else {
        return BiquadCoeffs { .. }, false;
    }
    if sample_rate == BIQUAD_ITU_REF_SR {
        return BiquadCoeffs {
            b0: 1.53512485958697,
            b1: -2.69169618940638,
            b2: 1.19839281085285,
            a1: -1.69065929318241,
            a2: 0.73248077421585,
        }, true;
    }

    let theta = DSP_PI * BIQUAD_ITU_PRE_F0 / sample_rate;
    let cos_t = dsp_cos(theta);
    guard cos_t > BIQUAD_MIN_A0_EPS else {
        return BiquadCoeffs { .. }, false;
    }
    let k = dsp_sin(theta) / cos_t;
    let k2 = k * k;
    let k_over_q = k / BIQUAD_ITU_PRE_Q;
    let vh = dsp_pow10(BIQUAD_ITU_PRE_G_DB * 0.05);
    let vb = dsp_pow10(BIQUAD_ITU_PRE_G_DB * 0.05 * BIQUAD_ITU_PRE_VB_EXP);

    let b0 = vh + vb * k_over_q + k2;
    let b1 = 2.0 * (k2 - vh);
    let b2 = vh - vb * k_over_q + k2;
    let a0 = 1.0 + k_over_q + k2;
    let a1 = 2.0 * (k2 - 1.0);
    let a2 = 1.0 - k_over_q + k2;
    return biquad_normalize(b0, b1, b2, a0, a1, a2);
}

// Designs the ITU-R BS.1770-4 Stage 2 K-weighting RLB high-pass filter (~38.135 Hz).
//
// Returns the exact ITU-R BS.1770-4 table coefficients at `48000.0` Hz and derives exact
// bilinear-transform coefficients for any other valid sample rate (`sample_rate > 2 * 38.135 Hz`).
//
// Example:
//     let rlb, ok = kometa_dsp::biquad_itu_k_rlb(44100.0);
//     assert(ok);
fn biquad_itu_k_rlb(sample_rate: f64) -> BiquadCoeffs, bool {
    guard dsp_is_finite(sample_rate) && sample_rate > 2.0 * BIQUAD_ITU_RLB_F0 else {
        return BiquadCoeffs { .. }, false;
    }
    if sample_rate == BIQUAD_ITU_REF_SR {
        return BiquadCoeffs {
            b0: 1.0,
            b1: -2.0,
            b2: 1.0,
            a1: -1.99004745483398,
            a2: 0.99007225036621,
        }, true;
    }

    let theta = DSP_PI * BIQUAD_ITU_RLB_F0 / sample_rate;
    let cos_t = dsp_cos(theta);
    guard cos_t > BIQUAD_MIN_A0_EPS else {
        return BiquadCoeffs { .. }, false;
    }
    let k = dsp_sin(theta) / cos_t;
    let k2 = k * k;
    let k_over_q = k / BIQUAD_ITU_RLB_Q;
    let a0 = 1.0 + k_over_q + k2;
    guard dsp_is_finite(a0) && a0 > BIQUAD_MIN_A0_EPS else {
        return BiquadCoeffs { .. }, false;
    }
    let inv_a0 = 1.0 / a0;
    let a1 = 2.0 * (k2 - 1.0) * inv_a0;
    let a2 = (1.0 - k_over_q + k2) * inv_a0;
    guard dsp_is_finite(a1) && dsp_is_finite(a2) else {
        return BiquadCoeffs { .. }, false;
    }
    return BiquadCoeffs {
        b0: 1.0,
        b1: -2.0,
        b2: 1.0,
        a1: a1,
        a2: a2,
    }, true;
}

// Processes a single `f32` audio sample through a Direct Form II Transposed biquad in `f64` precision.
//
// Non-finite inputs (`NaN`, `+/-Inf`) are sanitized to `0.0`. If internal state becomes non-finite,
// the state registers are zeroed and `0.0` is returned. Subnormal delay states below `1e-24` are
// flushed to `0.0` to prevent denormal slowdowns.
//
// Example:
//     let y = coeffs.process_sample(state, 0.5);
inline fn process_sample(c: const BiquadCoeffs&, st: BiquadState&, x: f32) -> f32 {
    let xf: f64 = if dsp_is_finite_f32(x) { x } else { 0.0 };
    let y = c.b0 * xf + st.z1;
    var z1 = c.b1 * xf - c.a1 * y + st.z2;
    var z2 = c.b2 * xf - c.a2 * y;

    if !dsp_is_finite(y) || !dsp_is_finite(z1) || !dsp_is_finite(z2) {
        st.z1 = 0.0;
        st.z2 = 0.0;
        return 0.0;
    }
    if z1 > -BIQUAD_DENORMAL_EPS && z1 < BIQUAD_DENORMAL_EPS {
        z1 = 0.0;
    }
    if z2 > -BIQUAD_DENORMAL_EPS && z2 < BIQUAD_DENORMAL_EPS {
        z2 = 0.0;
    }
    st.z1 = z1;
    st.z2 = z2;

    let out = y as f32;
    return if dsp_is_finite_f32(out) { out } else { 0.0 };
}

// Filters a mono `f32` audio buffer in place without bounds checks or allocations.
//
// Example:
//     coeffs.process_mono(state, samples);
checkfree fn process_mono(c: const BiquadCoeffs&, st: BiquadState&, buf: f32[:]) {
    for i in 0..buf.len {
        buf[i] = c.process_sample(st, buf[i]);
    }
}

// Filters an interleaved stereo `f32` buffer (`L, R, L, R, ...`) in place without bounds checks.
// If `buf.len` is odd, the trailing unpaired sample is left untouched.
//
// Example:
//     stereo.process_stereo(interleaved);
checkfree fn process_stereo(f: BiquadStereo&, buf: f32[:]) {
    let odd = (buf.len & 1) != 0;
    let last = buf.len - 1;
    for i in 0..buf.len {
        if odd && i == last {
            break;
        }
        if (i & 1) == 0 {
            buf[i] = f.coeffs.process_sample(f.left, buf[i]);
        } else {
            buf[i] = f.coeffs.process_sample(f.right, buf[i]);
        }
    }
}

// Clears the DF-II-T delay registers of a mono biquad state back to zero.
fn reset(st: BiquadState&) {
    st.z1 = 0.0;
    st.z2 = 0.0;
}

// Clears both left and right DF-II-T delay registers of a stereo biquad filter back to zero.
fn reset(f: BiquadStereo&) {
    f.left.reset();
    f.right.reset();
}

// Evaluates `atan(z)` on `[0.0, 1.0]` via `PI/12` reduction and a degree-23 polynomial (< 1e-15 error).
fn biquad_atan_unit(z: f64) -> f64 {
    var w = z;
    var offset = 0.0;
    if z > BIQUAD_TAN_PI_12 {
        w = (BIQUAD_SQRT3 * z - 1.0) / (z + BIQUAD_SQRT3);
        offset = BIQUAD_PI_6;
    }
    let w2 = w * w;
    var p: f64 = -1.0 / 23.0;
    p = p * w2 + (1.0 / 21.0);
    p = p * w2 - (1.0 / 19.0);
    p = p * w2 + (1.0 / 17.0);
    p = p * w2 - (1.0 / 15.0);
    p = p * w2 + (1.0 / 13.0);
    p = p * w2 - (1.0 / 11.0);
    p = p * w2 + (1.0 / 9.0);
    p = p * w2 - (1.0 / 7.0);
    p = p * w2 + (1.0 / 5.0);
    p = p * w2 - (1.0 / 3.0);
    p = p * w2 + 1.0;
    return offset + w * p;
}

// Pure-Goose `atan2(y, x)` returning angle in `[-PI, PI]` (`0.0` for non-finite inputs or `(0, 0)`).
fn biquad_atan2(y: f64, x: f64) -> f64 {
    guard dsp_is_finite(y) && dsp_is_finite(x) else {
        return 0.0;
    }
    if x == 0.0 {
        if y > 0.0 {
            return DSP_HALF_PI;
        }
        if y < 0.0 {
            return -DSP_HALF_PI;
        }
        return 0.0;
    }
    if y == 0.0 {
        return if x > 0.0 { 0.0 } else { DSP_PI };
    }
    let abs_y = if y < 0.0 { -y } else { y };
    let abs_x = if x < 0.0 { -x } else { x };
    let a = if abs_x >= abs_y {
        biquad_atan_unit(abs_y / abs_x)
    } else {
        DSP_HALF_PI - biquad_atan_unit(abs_x / abs_y)
    };
    if x > 0.0 {
        return if y >= 0.0 { a } else { -a };
    }
    return if y >= 0.0 { DSP_PI - a } else { a - DSP_PI };
}

inline fn biquad_freq_valid(c: const BiquadCoeffs&, sample_rate: f64, freq_hz: f64) -> bool {
    return dsp_is_finite(sample_rate)
        && dsp_is_finite(freq_hz)
        && dsp_is_finite(c.b0)
        && dsp_is_finite(c.b1)
        && dsp_is_finite(c.b2)
        && dsp_is_finite(c.a1)
        && dsp_is_finite(c.a2)
        && sample_rate > 0.0
        && freq_hz >= 0.0
        && freq_hz <= 0.5 * sample_rate;
}

inline fn biquad_poly_mag2(c0: f64, c1: f64, c2: f64, phi: f64, psi: f64) -> f64 {
    if phi <= 0.5 {
        let sum = c0 + c1 + c2;
        return sum * sum
            - 4.0 * phi * (c0 * c1 + 4.0 * c0 * c2 + c1 * c2)
            + 16.0 * phi * phi * c0 * c2;
    }
    let alt = c0 - c1 + c2;
    return alt * alt
        + 4.0 * psi * (c0 * c1 - 4.0 * c0 * c2 + c1 * c2)
        + 16.0 * psi * psi * c0 * c2;
}

struct BiquadComplex {
    re: f64 = 0.0,
    im: f64 = 0.0,
}

inline fn biquad_poly_complex(
    c0:    f64,
    c1:    f64,
    c2:    f64,
    phi:   f64,
    psi:   f64,
    cos_w: f64,
    sin_w: f64,
) -> BiquadComplex {
    let re = if phi <= 0.5 {
        (c0 + c1 + c2) - 2.0 * phi * (c1 + 4.0 * c2) + 8.0 * phi * phi * c2
    } else {
        (c0 - c1 + c2) + 2.0 * psi * (c1 - 4.0 * c2) + 8.0 * psi * psi * c2
    };
    return BiquadComplex {
        re: re,
        im: -sin_w * (c1 + 2.0 * c2 * cos_w),
    };
}

// Evaluates the complex frequency response `H(e^(j*w))` at `freq_hz`, returning
// `(linear_magnitude, phase_radians)` with `phase_radians` in `[-PI, PI]`.
//
// Uses a cancellation-free half-angle formulation for magnitude and complex ratio phase,
// returning `(0.0, 0.0)` for invalid or non-finite parameters.
//
// Example:
//     let mag, phase = coeffs.frequency_response(48000.0, 1000.0);
fn frequency_response(c: const BiquadCoeffs&, sample_rate: f64, freq_hz: f64) -> f64, f64 {
    guard biquad_freq_valid(c, sample_rate, freq_hz) else {
        return 0.0, 0.0;
    }

    let half_w = DSP_PI * freq_hz / sample_rate;
    let s = dsp_sin(half_w);
    let c_half = dsp_cos(half_w);
    let phi = s * s;
    let psi = c_half * c_half;
    let cos_w = 1.0 - 2.0 * phi;
    let sin_w = 2.0 * s * c_half;

    let num2 = biquad_poly_mag2(c.b0, c.b1, c.b2, phi, psi);
    let den2 = biquad_poly_mag2(1.0, c.a1, c.a2, phi, psi);
    guard dsp_is_finite(num2) && dsp_is_finite(den2) else {
        return 0.0, 0.0;
    }
    guard den2 > BIQUAD_MIN_DEN2_EPS else {
        return dsp_db_to_lin(BIQUAD_MAX_GAIN_DB), 0.0;
    }

    let mag = if num2 > 0.0 { dsp_sqrt(num2 / den2) } else { 0.0 };
    guard mag > 0.0 else {
        return 0.0, 0.0;
    }
    let n = biquad_poly_complex(c.b0, c.b1, c.b2, phi, psi, cos_w, sin_w);
    let d = biquad_poly_complex(1.0, c.a1, c.a2, phi, psi, cos_w, sin_w);
    let h_re = n.re * d.re + n.im * d.im;
    let h_im = n.im * d.re - n.re * d.im;
    return mag, biquad_atan2(h_im, h_re);
}

// Evaluates the frequency-response magnitude `20 * log10(|H(e^(j*w))|)` in decibels at `freq_hz`.
//
// Uses the numerically stable half-angle `sin^2(w / 2)` formulation to avoid low-frequency
// cancellation, returning `DSP_DB_FLOOR` (`-120.0` dB) for invalid inputs or deep nulls.
//
// Example:
//     let db = coeffs.magnitude_db(48000.0, 1000.0);
fn magnitude_db(c: const BiquadCoeffs&, sample_rate: f64, freq_hz: f64) -> f64 {
    guard biquad_freq_valid(c, sample_rate, freq_hz) else {
        return DSP_DB_FLOOR;
    }

    let half_w = DSP_PI * freq_hz / sample_rate;
    let s = dsp_sin(half_w);
    let c_half = dsp_cos(half_w);
    let phi = s * s;
    let psi = c_half * c_half;

    let num2 = biquad_poly_mag2(c.b0, c.b1, c.b2, phi, psi);
    let den2 = biquad_poly_mag2(1.0, c.a1, c.a2, phi, psi);

    guard dsp_is_finite(num2) && dsp_is_finite(den2) && num2 > 0.0 else {
        return DSP_DB_FLOOR;
    }
    guard den2 > BIQUAD_MIN_DEN2_EPS else {
        return BIQUAD_MAX_GAIN_DB;
    }
    return dsp_lin_to_db(dsp_sqrt(num2 / den2));
}
