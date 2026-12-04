// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose ITU-R BS.1770-4 / EBU R128 real-time loudness meter and smooth
// automatic loudness-leveling gain calculator (`x86_64`, `arm64`, and `wasm32`).
// Zero heap allocations, `f64` K-weighting internal precision, `f32` stereo PCM input.
namespace kometa_dsp;

import std;
import .math;

// Number of 100 ms blocks in the 3.0 s Short-Term loudness window.
const LUFS_BLOCK_COUNT_3S: i64 = 30;

// Number of 100 ms blocks in the 400 ms Momentary loudness window.
const LUFS_MOMENTARY_BLOCKS: i64 = 4;

// Floor loudness value in LUFS for silence or sub-threshold energy.
const LUFS_FLOOR: f64 = -70.0;

// Default target loudness in LUFS for radio station leveling.
const LUFS_DEFAULT_TARGET: f64 = -16.0;

// Maximum automatic makeup gain in decibels.
const LUFS_MAX_GAIN_DB: f64 = 12.0;

// Maximum automatic attenuation in decibels.
const LUFS_MIN_GAIN_DB: f64 = -12.0;

const LUFS_MIN_SAMPLE_RATE:     u32 = 8000;
const LUFS_MAX_SAMPLE_RATE:     u32 = 192000;
const LUFS_DEFAULT_SAMPLE_RATE: u32 = 48000;
const LUFS_BLOCKS_PER_SEC:      i64 = 10;

const LUFS_OFFSET_DB:          f64 = -0.691;
const LUFS_MIN_ENERGY_EPS:     f64 = 1e-12;
const LUFS_SILENCE_GATE_LUFS:  f64 = -55.0;
const LUFS_MIN_TARGET:         f64 = -60.0;
const LUFS_MAX_TARGET:         f64 = 0.0;
const LUFS_MAX_SAMPLE_ABS:     f32 = 1000.0;
const LUFS_PEAK_BLOCK_DECAY:   f64 = 0.9440608762859234; // 10^(-0.5 / 20) per 100 ms (-5 dB/s)
const LUFS_GAIN_ATTACK_ALPHA:  f64 = 0.35;               // Faster attenuation when loud
const LUFS_GAIN_RELEASE_ALPHA: f64 = 0.15;               // Gentler makeup boost when quiet
const LUFS_GAIN_SILENCE_ALPHA: f64 = 0.08;               // Slow return toward 0 dB in silence

// ITU-R BS.1770-4 K-weighting analog prototype parameters (De Man / libebur128).
const LUFS_PRE_F0: f64 = 1681.974450955533;
const LUFS_PRE_Q:  f64 = 0.7071752369554196;
const LUFS_PRE_VH: f64 = 1.584864701130855; // 10^(3.999843853973347 / 20)
const LUFS_PRE_VB: f64 = 1.258720930232562; // VH^0.4996667741545416
const LUFS_RLB_F0: f64 = 38.13547087602444;
const LUFS_RLB_Q:  f64 = 0.5003270373238773;

// Verbatim ITU-R BS.1770-4 Table 1 & Table 2 coefficients at 48000 Hz.
const LUFS_48K_PRE_B0: f64 = 1.53512485958697;
const LUFS_48K_PRE_B1: f64 = -2.69169618940638;
const LUFS_48K_PRE_B2: f64 = 1.19839281085285;
const LUFS_48K_PRE_A1: f64 = -1.69065929318241;
const LUFS_48K_PRE_A2: f64 = 0.73248077421585;

const LUFS_48K_RLB_B0: f64 = 1.0;
const LUFS_48K_RLB_B1: f64 = -2.0;
const LUFS_48K_RLB_B2: f64 = 1.0;
const LUFS_48K_RLB_A1: f64 = -1.99004745483398;
const LUFS_48K_RLB_A2: f64 = 0.99007225036621;

// Stereo Transposed Direct Form II biquad stage used for ITU-R BS.1770-4 K-weighting.
struct LufsKFilter {
    b0:   f64 = 1.0,
    b1:   f64 = 0.0,
    b2:   f64 = 0.0,
    a1:   f64 = 0.0,
    a2:   f64 = 0.0,
    z1_l: f64 = 0.0,
    z2_l: f64 = 0.0,
    z1_r: f64 = 0.0,
    z2_r: f64 = 0.0,
}

// Instantaneous loudness, sample peak, and smoothed auto-gain snapshot.
struct LufsReading {
    momentary_lufs:      f64  = LUFS_FLOOR,
    short_term_lufs:     f64  = LUFS_FLOOR,
    peak_dbfs:           f64  = DSP_DB_FLOOR,
    recommended_gain_db: f64  = 0.0,
    valid_momentary:     bool = false,
    valid_short_term:    bool = false,
}

// Real-time ITU-R BS.1770-4 / EBU R128 loudness meter with 30 x 100 ms ring blocks.
struct LufsMeter {
    sample_rate:      u32         = LUFS_DEFAULT_SAMPLE_RATE,
    block_samples:    i64         = 4800,
    pre:              LufsKFilter = LufsKFilter { .. },
    rlb:              LufsKFilter = LufsKFilter { .. },
    ring_energy:      f64[30]     = [0.0; 30],
    ring_pos:         i64         = 0,
    blocks_filled:    i64         = 0,
    cur_energy:       f64         = 0.0,
    cur_samples:      i64         = 0,
    window_peak:      f64         = 0.0,
    target_lufs:      f64         = LUFS_DEFAULT_TARGET,
    smoothed_gain_db: f64         = 0.0,
    has_gain:         bool        = false,
}

// Computes `tan(x)` using freestanding `dsp_sin` and `dsp_cos`.
inline fn lufs_tan(x: f64) -> f64 {
    let c = dsp_cos(x);
    guard c > 1e-12 || c < -1e-12 else { return 0.0; }
    return dsp_sin(x) / c;
}

// Designs Stage 1 (head-acoustic high-shelf pre-filter) for `sample_rate`.
fn lufs_design_pre(sample_rate: u32) -> LufsKFilter {
    if sample_rate == LUFS_DEFAULT_SAMPLE_RATE {
        return LufsKFilter {
            b0:   LUFS_48K_PRE_B0,
            b1:   LUFS_48K_PRE_B1,
            b2:   LUFS_48K_PRE_B2,
            a1:   LUFS_48K_PRE_A1,
            a2:   LUFS_48K_PRE_A2,
            z1_l: 0.0,
            z2_l: 0.0,
            z1_r: 0.0,
            z2_r: 0.0,
        };
    }
    let fs = sample_rate as f64;
    let k = lufs_tan(DSP_PI * LUFS_PRE_F0 / fs);
    let k2 = k * k;
    let k_over_q = k / LUFS_PRE_Q;
    let inv_a0 = 1.0 / (1.0 + k_over_q + k2);
    return LufsKFilter {
        b0:   (LUFS_PRE_VH + LUFS_PRE_VB * k_over_q + k2) * inv_a0,
        b1:   2.0 * (k2 - LUFS_PRE_VH) * inv_a0,
        b2:   (LUFS_PRE_VH - LUFS_PRE_VB * k_over_q + k2) * inv_a0,
        a1:   2.0 * (k2 - 1.0) * inv_a0,
        a2:   (1.0 - k_over_q + k2) * inv_a0,
        z1_l: 0.0,
        z2_l: 0.0,
        z1_r: 0.0,
        z2_r: 0.0,
    };
}

// Designs Stage 2 (RLB high-pass weighting filter) for `sample_rate`.
fn lufs_design_rlb(sample_rate: u32) -> LufsKFilter {
    if sample_rate == LUFS_DEFAULT_SAMPLE_RATE {
        return LufsKFilter {
            b0:   LUFS_48K_RLB_B0,
            b1:   LUFS_48K_RLB_B1,
            b2:   LUFS_48K_RLB_B2,
            a1:   LUFS_48K_RLB_A1,
            a2:   LUFS_48K_RLB_A2,
            z1_l: 0.0,
            z2_l: 0.0,
            z1_r: 0.0,
            z2_r: 0.0,
        };
    }
    let fs = sample_rate as f64;
    let k = lufs_tan(DSP_PI * LUFS_RLB_F0 / fs);
    let k2 = k * k;
    let k_over_q = k / LUFS_RLB_Q;
    let inv_a0 = 1.0 / (1.0 + k_over_q + k2);
    return LufsKFilter {
        b0:   1.0,
        b1:   -2.0,
        b2:   1.0,
        a1:   2.0 * (k2 - 1.0) * inv_a0,
        a2:   (1.0 - k_over_q + k2) * inv_a0,
        z1_l: 0.0,
        z2_l: 0.0,
        z1_r: 0.0,
        z2_r: 0.0,
    };
}

// Clears delay elements of a single K-weighting biquad stage without altering coefficients.
checkfree fn lufs_reset_filter_state(f: LufsKFilter&) {
    f.z1_l = 0.0;
    f.z2_l = 0.0;
    f.z1_r = 0.0;
    f.z2_r = 0.0;
}

// Advances one stereo sample pair through a Transposed Direct Form II K-weighting stage.
checkfree fn lufs_kfilter_step(f: LufsKFilter&, xl: f64, xr: f64) -> f64, f64 {
    let yl = f.b0 * xl + f.z1_l;
    f.z1_l = f.b1 * xl - f.a1 * yl + f.z2_l;
    f.z2_l = f.b2 * xl - f.a2 * yl;

    let yr = f.b0 * xr + f.z1_r;
    f.z1_r = f.b1 * xr - f.a1 * yr + f.z2_r;
    f.z2_r = f.b2 * xr - f.a2 * yr;

    return yl, yr;
}

// Filters one sanitized stereo pair through both K-weighting stages and accumulates energy and peak.
checkfree fn lufs_accumulate_pair(m: LufsMeter&, xl: f64, xr: f64) {
    let abs_l = if xl < 0.0 { -xl } else { xl };
    let abs_r = if xr < 0.0 { -xr } else { xr };
    if abs_l > m.window_peak {
        m.window_peak = abs_l;
    }
    if abs_r > m.window_peak {
        m.window_peak = abs_r;
    }

    let pl, pr = lufs_kfilter_step(m.pre, xl, xr);
    let kl, kr = lufs_kfilter_step(m.rlb, pl, pr);
    m.cur_energy += kl * kl + kr * kr;
    m.cur_samples += 1;
}

// Computes the mean square energy over the 4 most recent 100 ms blocks (400 ms Momentary window).
checkfree fn lufs_mean_energy_momentary(m: const LufsMeter&) -> f64 {
    let pos = m.ring_pos;
    guard pos >= 0 && pos < 30 else { return 0.0; }
    let i0 = (pos + 29) % 30;
    let i1 = (pos + 28) % 30;
    let i2 = (pos + 27) % 30;
    let i3 = (pos + 26) % 30;
    return (m.ring_energy[i0] + m.ring_energy[i1] + m.ring_energy[i2] + m.ring_energy[i3]) * 0.25;
}

// Computes the mean square energy across all 30 blocks (3.0 s Short-Term window).
checkfree fn lufs_mean_energy_short_term(m: const LufsMeter&) -> f64 {
    var sum: f64 = 0.0;
    for i in 0..30 {
        sum += m.ring_energy[i];
    }
    return sum / (LUFS_BLOCK_COUNT_3S as f64);
}

// Converts stereo K-weighted mean-square sum to LUFS, floored at `LUFS_FLOOR`.
inline fn lufs_energy_to_lufs(mean_sq: f64) -> f64 {
    if !dsp_is_finite(mean_sq) || mean_sq <= LUFS_MIN_ENERGY_EPS {
        return LUFS_FLOOR;
    }
    let val = LUFS_OFFSET_DB + 10.0 * dsp_log10(mean_sq);
    if !dsp_is_finite(val) || val < LUFS_FLOOR {
        return LUFS_FLOOR;
    }
    return val;
}

// Updates the smoothed automatic gain estimate after each committed 100 ms block.
fn lufs_update_auto_gain(m: LufsMeter&) {
    guard m.blocks_filled >= LUFS_MOMENTARY_BLOCKS else { return; }

    let measured = if m.blocks_filled >= LUFS_BLOCK_COUNT_3S {
        lufs_energy_to_lufs(lufs_mean_energy_short_term(m))
    } else {
        lufs_energy_to_lufs(lufs_mean_energy_momentary(m))
    };

    if measured < LUFS_SILENCE_GATE_LUFS {
        if m.has_gain {
            m.smoothed_gain_db += LUFS_GAIN_SILENCE_ALPHA * (0.0 - m.smoothed_gain_db);
        } else {
            m.smoothed_gain_db = 0.0;
        }
        return;
    }

    let desired = clamp(m.target_lufs - measured, LUFS_MIN_GAIN_DB, LUFS_MAX_GAIN_DB);
    let alpha = if desired < m.smoothed_gain_db {
        LUFS_GAIN_ATTACK_ALPHA
    } else {
        LUFS_GAIN_RELEASE_ALPHA
    };
    m.smoothed_gain_db = clamp(
        m.smoothed_gain_db + alpha * (desired - m.smoothed_gain_db),
        LUFS_MIN_GAIN_DB,
        LUFS_MAX_GAIN_DB,
    );
    m.has_gain = true;
}

// Commits the accumulated 100 ms energy block into the 30-block ring and refreshes auto-gain.
fn lufs_commit_block(m: LufsMeter&) {
    guard m.block_samples > 0 else { return; }
    let mean_sq = m.cur_energy / (m.block_samples as f64);
    let idx = if m.ring_pos >= 0 && m.ring_pos < LUFS_BLOCK_COUNT_3S { m.ring_pos } else { 0 };
    m.ring_energy[idx] = mean_sq;
    m.ring_pos = (idx + 1) % LUFS_BLOCK_COUNT_3S;
    if m.blocks_filled < LUFS_BLOCK_COUNT_3S {
        m.blocks_filled += 1;
    }
    m.cur_energy = 0.0;
    m.cur_samples = 0;

    lufs_update_auto_gain(m);
}

// Initializes an ITU-R BS.1770-4 / EBU R128 loudness meter for `sample_rate` (8000..192000 Hz)
// and desired normalization `target_lufs` (default `-16.0` LUFS). Returns `(meter, ok)`.
//
// Example:
//   var meter, ok = kometa_dsp::lufs_init(48000);
//   assert(ok);
fn lufs_init(sample_rate: u32, target_lufs: f64 = LUFS_DEFAULT_TARGET) -> LufsMeter, bool {
    guard sample_rate >= LUFS_MIN_SAMPLE_RATE && sample_rate <= LUFS_MAX_SAMPLE_RATE else {
        return LufsMeter {
            sample_rate:   0,
            block_samples: 0,
            ..
        }, false;
    }
    guard dsp_is_finite(target_lufs) else {
        return LufsMeter {
            sample_rate:   0,
            block_samples: 0,
            ..
        }, false;
    }

    let clamped_target = clamp(target_lufs, LUFS_MIN_TARGET, LUFS_MAX_TARGET);
    let block_samples = (sample_rate as i64) / LUFS_BLOCKS_PER_SEC;
    return LufsMeter {
        sample_rate:      sample_rate,
        block_samples:    block_samples,
        pre:              lufs_design_pre(sample_rate),
        rlb:              lufs_design_rlb(sample_rate),
        ring_energy:      [0.0; 30],
        ring_pos:         0,
        blocks_filled:    0,
        cur_energy:       0.0,
        cur_samples:      0,
        window_peak:      0.0,
        target_lufs:      clamped_target,
        smoothed_gain_db: 0.0,
        has_gain:         false,
    }, true;
}

// Resets filter delay lines, energy ring buffer, peak tracker, and gain smoother
// while preserving `sample_rate`, filter coefficients, and `target_lufs`.
//
// Example:
//   kometa_dsp::lufs_reset(meter);
fn lufs_reset(m: LufsMeter&) {
    lufs_reset_filter_state(m.pre);
    lufs_reset_filter_state(m.rlb);
    for i in 0..30 {
        m.ring_energy[i] = 0.0;
    }
    m.ring_pos = 0;
    m.blocks_filled = 0;
    m.cur_energy = 0.0;
    m.cur_samples = 0;
    m.window_peak = 0.0;
    m.smoothed_gain_db = 0.0;
    m.has_gain = false;
}

// Returns the current Momentary (400 ms) and Short-Term (3.0 s) loudness reading,
// sample peak in dBFS, and smoothed automatic gain recommendation without consuming input.
//
// Example:
//   let snap = kometa_dsp::lufs_current(meter);
fn lufs_current(m: const LufsMeter&) -> LufsReading {
    let valid_m = m.blocks_filled >= LUFS_MOMENTARY_BLOCKS;
    let valid_s = m.blocks_filled >= LUFS_BLOCK_COUNT_3S;

    var mom = LUFS_FLOOR;
    if valid_m {
        mom = lufs_energy_to_lufs(lufs_mean_energy_momentary(m));
    }

    var st = LUFS_FLOOR;
    if valid_s {
        st = lufs_energy_to_lufs(lufs_mean_energy_short_term(m));
    }

    let peak_db = dsp_lin_to_db(m.window_peak);
    let gain_db = if dsp_is_finite(m.smoothed_gain_db) {
        clamp(m.smoothed_gain_db, LUFS_MIN_GAIN_DB, LUFS_MAX_GAIN_DB)
    } else {
        0.0
    };

    return LufsReading {
        momentary_lufs:      mom,
        short_term_lufs:     st,
        peak_dbfs:           peak_db,
        recommended_gain_db: gain_db,
        valid_momentary:     valid_m,
        valid_short_term:    valid_s,
    };
}

// Feeds interleaved stereo `f32` PCM frames (`[L0, R0, L1, R1, ...]`) into the loudness
// meter and returns the updated `LufsReading`. Non-finite samples (`NaN`, `+/-Inf`) are
// safely sanitized to `0.0`, and any trailing unpaired sample is ignored.
//
// Example:
//   var pcm: f32[960] = [0.0; 960];
//   let reading = kometa_dsp::lufs_feed_stereo(meter, pcm);
fn lufs_feed_stereo(m: LufsMeter&, interleaved_pcm: const f32[:]) -> LufsReading {
    guard m.block_samples > 0 else {
        return lufs_current(m);
    }

    var i: i64 = 0;
    while i + 1 < interleaved_pcm.len {
        if m.cur_samples == 0 && m.blocks_filled > 0 {
            m.window_peak *= LUFS_PEAK_BLOCK_DECAY;
            if m.window_peak < DSP_MIN_LIN_EPS {
                m.window_peak = 0.0;
            }
        }

        let xl = dsp_sanitize_f32(interleaved_pcm[i], -LUFS_MAX_SAMPLE_ABS, LUFS_MAX_SAMPLE_ABS) as f64;
        let xr = dsp_sanitize_f32(interleaved_pcm[i + 1], -LUFS_MAX_SAMPLE_ABS, LUFS_MAX_SAMPLE_ABS) as f64;
        lufs_accumulate_pair(m, xl, xr);

        if m.cur_samples >= m.block_samples {
            lufs_commit_block(m);
        }
        i += 2;
    }

    return lufs_current(m);
}
