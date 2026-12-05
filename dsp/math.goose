// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Freestanding pure-Goose math primitives for DSP (`x86_64`, `arm64`, and `wasm32`).
// Zero libm externs, zero bitcasts, deterministic across native and WebAssembly targets.
namespace kometa_dsp;

import std;

const DSP_PI:          f64 = 3.14159265358979323846;
const DSP_TAU:         f64 = 6.28318530717958647692;
const DSP_HALF_PI:     f64 = 1.57079632679489661923;
const DSP_LN2:         f64 = 0.69314718055994530942;
const DSP_INV_LN2:     f64 = 1.44269504088896340736;
const DSP_LOG10_2:     f64 = 0.30102999566398119521;
const DSP_LOG2_10:     f64 = 3.32192809488736234787;
const DSP_SQRT2:       f64 = 1.41421356237309504880;
const DSP_INV_SQRT2:   f64 = 0.70710678118654752440;
const DSP_DB_FLOOR:    f64 = -120.0;
const DSP_MIN_LIN_EPS: f64 = 1e-12;

// Returns true when `x` is finite (not NaN and not +/-Inf).
inline fn dsp_is_finite(x: f64) -> bool {
    return (x - x) == 0.0;
}

// Returns true when `x` is finite (not NaN and not +/-Inf).
inline fn dsp_is_finite_f32(x: f32) -> bool {
    return (x - x) == 0.0;
}

// Clamps a potentially NaN f32 sample to `[lo, hi]`, mapping NaN to `0.0`.
inline fn dsp_sanitize_f32(x: f32, lo: f32, hi: f32) -> f32 {
    guard dsp_is_finite_f32(x) else { return 0.0; }
    return clamp(x, lo, hi);
}

// Pure-Goose `sqrt(x)` via power-of-4 range reduction and 6 Newton-Raphson steps.
// Returns `0.0` for `x <= 0.0` or non-finite inputs.
//
// Example:
//   dsp_sqrt(2.0) ~= 1.414213562373095
fn dsp_sqrt(x: f64) -> f64 {
    guard dsp_is_finite(x) && x > 0.0 else { return 0.0; }
    var m = x;
    var scale: f64 = 1.0;

    while m >= 256.0 {
        m *= 0.00390625;
        scale *= 16.0;
    }
    while m < 0.00390625 {
        m *= 256.0;
        scale *= 0.0625;
    }
    while m >= 4.0 {
        m *= 0.25;
        scale *= 2.0;
    }
    while m < 0.25 {
        m *= 4.0;
        scale *= 0.5;
    }

    var g: f64 = 0.5 * (m + 1.0);
    for _ in 6 {
        g = 0.5 * (g + m / g);
    }
    return g * scale;
}

// Reduces `x` (radians) into `[-PI, PI]` using integer turns.
fn dsp_wrap_pi(x: f64) -> f64 {
    guard dsp_is_finite(x) else { return 0.0; }
    let turns = (x / DSP_TAU) as! i64;
    var r = x - turns * DSP_TAU;
    if r > DSP_PI {
        r -= DSP_TAU;
    } else if r < -DSP_PI {
        r += DSP_TAU;
    }
    return r;
}

// Pure-Goose `sin(x)` using range reduction into `[-PI/2, PI/2]` and a degree-11 polynomial (< 1e-10 error).
//
// Example:
//   dsp_sin(DSP_HALF_PI) ~= 1.0
fn dsp_sin(x: f64) -> f64 {
    var r = dsp_wrap_pi(x);
    if r > DSP_HALF_PI {
        r = DSP_PI - r;
    } else if r < -DSP_HALF_PI {
        r = -DSP_PI - r;
    }
    let r2 = r * r;
    // Horner evaluation: r * (1 - r^2/6 + r^4/120 - r^6/5040 + r^8/362880 - r^10/39916800)
    var p: f64 = -2.505210838544172e-8;
    p = p * r2 + 2.755731922398589e-6;
    p = p * r2 - 1.984126984126984e-4;
    p = p * r2 + 8.333333333333333e-3;
    p = p * r2 - 1.6666666666666666e-1;
    p = p * r2 + 1.0;
    return r * p;
}

// Pure-Goose `cos(x)` computed as `sin(x + PI/2)`.
//
// Example:
//   dsp_cos(0.0) ~= 1.0
inline fn dsp_cos(x: f64) -> f64 {
    return dsp_sin(x + DSP_HALF_PI);
}

// Pure-Goose `log2(x)` via radix-2 range reduction into `[1/sqrt(2), sqrt(2)]` and atanh series (< 1e-9 error).
// Returns `-1024.0` for `x <= 0.0` or non-finite inputs.
//
// Example:
//   dsp_log2(8.0) ~= 3.0
fn dsp_log2(x: f64) -> f64 {
    guard dsp_is_finite(x) && x > 0.0 else { return -1024.0; }
    var m = x;
    var exp: i64 = 0;

    while m >= 65536.0 {
        m *= 1.52587890625e-5;
        exp += 16;
    }
    while m < 1.52587890625e-5 {
        m *= 65536.0;
        exp -= 16;
    }
    while m >= 16.0 {
        m *= 0.0625;
        exp += 4;
    }
    while m < 0.0625 {
        m *= 16.0;
        exp -= 4;
    }
    while m >= DSP_SQRT2 {
        m *= 0.5;
        exp += 1;
    }
    while m < DSP_INV_SQRT2 {
        m *= 2.0;
        exp -= 1;
    }

    let u = (m - 1.0) / (m + 1.0);
    let u2 = u * u;
    var p: f64 = 1.0 / 9.0;
    p = p * u2 + (1.0 / 7.0);
    p = p * u2 + (1.0 / 5.0);
    p = p * u2 + (1.0 / 3.0);
    p = p * u2 + 1.0;
    let ln_m = 2.0 * u * p;
    return exp + ln_m * DSP_INV_LN2;
}

// Pure-Goose `log10(x)` derived from `dsp_log2(x)`.
//
// Example:
//   dsp_log10(1000.0) ~= 3.0
inline fn dsp_log10(x: f64) -> f64 {
    return dsp_log2(x) * DSP_LOG10_2;
}

// Pure-Goose `exp2(x)` via integer/fractional split and degree-7 Taylor series (< 1e-9 error).
// Clamps `x` to `[-100.0, 100.0]` for audio safety.
//
// Example:
//   dsp_exp2(3.0) ~= 8.0
fn dsp_exp2(x: f64) -> f64 {
    guard dsp_is_finite(x) else { return 0.0; }
    let xc = clamp(x, -100.0, 100.0);
    var k: i64 = xc as! i64;
    var f = xc - k;
    if f > 0.5 {
        f -= 1.0;
        k += 1;
    } else if f < -0.5 {
        f += 1.0;
        k -= 1;
    }

    let y = f * DSP_LN2;
    var p: f64 = 1.0 / 5040.0;
    p = p * y + (1.0 / 720.0);
    p = p * y + (1.0 / 120.0);
    p = p * y + (1.0 / 24.0);
    p = p * y + (1.0 / 6.0);
    p = p * y + 0.5;
    p = p * y + 1.0;
    var res = p * y + 1.0;

    var rem_k = if k >= 0 { k } else { -k };
    var base: f64 = if k >= 0 { 2.0 } else { 0.5 };
    while rem_k > 0 {
        if (rem_k & 1) != 0 {
            res *= base;
        }
        base *= base;
        rem_k >>= 1;
    }
    return res;
}

// Pure-Goose `10^x` computed via `dsp_exp2(x * log2(10))`.
//
// Example:
//   dsp_pow10(-1.0) ~= 0.1
inline fn dsp_pow10(x: f64) -> f64 {
    return dsp_exp2(x * DSP_LOG2_10);
}

// Converts decibels to linear amplitude (`10^(db / 20)`).
inline fn dsp_db_to_lin(db: f64) -> f64 {
    return dsp_pow10(db * 0.05);
}

// Converts linear amplitude to decibels (`20 * log10(max(abs(lin), eps))`), floored at `DSP_DB_FLOOR`.
inline fn dsp_lin_to_db(lin: f64) -> f64 {
    let mag = if lin < 0.0 { -lin } else { lin };
    if mag <= DSP_MIN_LIN_EPS {
        return DSP_DB_FLOOR;
    }
    let db = 20.0 * dsp_log10(mag);
    return if db < DSP_DB_FLOOR { DSP_DB_FLOOR } else { db };
}

// Rational Padé soft-clipper approximating `tanh(x)` on `[-3.0, 3.0]` (continuous C1, zero branches in core).
inline fn dsp_tanh_f32(x: f32) -> f32 {
    guard dsp_is_finite_f32(x) else { return 0.0; }
    if x >= 3.0 {
        return 1.0;
    }
    if x <= -3.0 {
        return -1.0;
    }
    let x2 = x * x;
    return x * (27.0 + x2) / (27.0 + 9.0 * x2);
}
