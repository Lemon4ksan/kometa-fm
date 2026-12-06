// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose freestanding deterministic audio signal generator (Sine, LogSweep,
// WhiteNoise, and Paul Kellet PinkNoise) for EQ and visualizer testing without files.
// Zero heap allocations, zero libm, zero os, `wasm32`-clean.
namespace kometa_dsp;

import std;
import .math;

const GEN_MIN_SR:         u32 = 8000;
const GEN_MAX_SR:         u32 = 384000;
const GEN_SWEEP_LO_HZ:    f64 = 20.0;
const GEN_SWEEP_HI_HZ:    f64 = 20000.0;
const GEN_SWEEP_PERIOD_S: f64 = 5.0;
const GEN_DEFAULT_SEED:   u64 = 0x9E37_79B9_7F4A_7C15;
const GEN_INV_53BIT:      f64 = 1.0 / 9007199254740992.0;

// Waveform type emitted by `SignalGenerator`.
enum GeneratorWave {
    Sine,
    LogSweep,
    WhiteNoise,
    PinkNoise,
}

// Deterministic zero-allocation stereo PCM signal generator.
struct SignalGenerator {
    wave:        GeneratorWave = GeneratorWave.Sine,
    sample_rate: u32           = 48000,
    freq_hz:     f64           = 1000.0,
    amp:         f32           = 0.5,
    phase:       f64           = 0.0,
    sweep_pos:   i64           = 0,
    sweep_len:   i64           = 240000,
    sweep_lo_hz: f64           = GEN_SWEEP_LO_HZ,
    sweep_k:     f64           = 0.0,
    rng:         u64           = GEN_DEFAULT_SEED,
    pink_b0:     f64           = 0.0,
    pink_b1:     f64           = 0.0,
    pink_b2:     f64           = 0.0,
    pink_b3:     f64           = 0.0,
    pink_b4:     f64           = 0.0,
    pink_b5:     f64           = 0.0,
    pink_b6:     f64           = 0.0,
}

// Resets oscillator phase, sweep timer, and PRNG/pink filter states.
fn reset(g: SignalGenerator&, seed: u64 = GEN_DEFAULT_SEED) {
    g.phase = 0.0;
    g.sweep_pos = 0;
    g.rng = if seed == 0 { GEN_DEFAULT_SEED } else { seed };
    g.pink_b0 = 0.0;
    g.pink_b1 = 0.0;
    g.pink_b2 = 0.0;
    g.pink_b3 = 0.0;
    g.pink_b4 = 0.0;
    g.pink_b5 = 0.0;
    g.pink_b6 = 0.0;
}

// Initializes `g` with `wave`, `sample_rate`, `freq_hz`, and amplitude `amp` (`[0.0, 1.0]`).
fn init(
    g:           SignalGenerator&,
    wave:        GeneratorWave,
    sample_rate: u32,
    freq_hz:     f64 = 1000.0,
    amp:         f32 = 0.5,
) -> bool {
    guard sample_rate >= GEN_MIN_SR && sample_rate <= GEN_MAX_SR else { return false; }
    guard dsp_is_finite(freq_hz) && freq_hz > 0.0 && freq_hz < 0.5 * sample_rate else { return false; }
    guard dsp_is_finite_f32(amp) && amp >= 0.0 && amp <= 1.0 else { return false; }

    g.wave = wave;
    g.sample_rate = sample_rate;
    g.freq_hz = freq_hz;
    g.amp = amp;
    let hi_hz = min(GEN_SWEEP_HI_HZ, 0.45 * sample_rate);
    let lo_hz = max(1.0, min(min(freq_hz, GEN_SWEEP_LO_HZ), hi_hz * 0.5));
    g.sweep_lo_hz = lo_hz;
    g.sweep_len = max(1, (GEN_SWEEP_PERIOD_S * sample_rate) as! i64);
    g.sweep_k = dsp_log2(hi_hz / lo_hz);
    g.reset(GEN_DEFAULT_SEED);
    return true;
}

inline fn gen_next_uniform(g: SignalGenerator&) -> f64 {
    var x = g.rng;
    if x == 0 {
        x = GEN_DEFAULT_SEED;
    }
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    g.rng = x;
    let u: f64 = (x >> 11) * GEN_INV_53BIT;
    return 2.0 * u - 1.0;
}

inline fn gen_next_sample(g: SignalGenerator&) -> f32 {
    let sr: f64 = g.sample_rate;
    var v: f64 = 0.0;

    match g.wave {
        Sine => {
            v = dsp_sin(g.phase);
            g.phase += DSP_TAU * g.freq_hz / sr;
            if g.phase >= DSP_TAU {
                g.phase -= DSP_TAU;
            }
        },
        LogSweep => {
            let t = (g.sweep_pos as f64) / g.sweep_len;
            let inst_hz = g.sweep_lo_hz * dsp_exp2(g.sweep_k * t);
            v = dsp_sin(g.phase);
            g.phase += DSP_TAU * inst_hz / sr;
            if g.phase >= DSP_TAU {
                g.phase -= DSP_TAU;
            }
            g.sweep_pos += 1;
            if g.sweep_pos >= g.sweep_len {
                g.sweep_pos = 0;
            }
        },
        WhiteNoise => {
            v = gen_next_uniform(g);
        },
        PinkNoise => {
            let w = gen_next_uniform(g);
            g.pink_b0 = 0.99886 * g.pink_b0 + w * 0.0555179;
            g.pink_b1 = 0.99332 * g.pink_b1 + w * 0.0750759;
            g.pink_b2 = 0.96900 * g.pink_b2 + w * 0.1538520;
            g.pink_b3 = 0.86650 * g.pink_b3 + w * 0.3104856;
            g.pink_b4 = 0.55000 * g.pink_b4 + w * 0.5329522;
            g.pink_b5 = -0.7616 * g.pink_b5 - w * 0.0168980;
            v = (g.pink_b0 + g.pink_b1 + g.pink_b2 + g.pink_b3 + g.pink_b4 + g.pink_b5 + g.pink_b6 + w * 0.5362) * 0.11;
            g.pink_b6 = w * 0.115926;
        },
    }

    return dsp_sanitize_f32((v * g.amp) as f32, -1.0, 1.0);
}

// Fills interleaved stereo `out_pcm` (`L, R, ...`) without heap allocations or bounds checks.
checkfree fn fill_stereo(g: SignalGenerator&, out_pcm: f32[:]) {
    let frames = out_pcm.len / 2;
    guard frames > 0 && frames * 2 <= out_pcm.len else { return; }
    for f in 0..frames {
        let s = gen_next_sample(g);
        let di = f * 2;
        out_pcm[di] = s;
        out_pcm[di + 1] = s;
    }
}
