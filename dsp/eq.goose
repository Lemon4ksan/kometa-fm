// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Equalizer APO-style multi-stage stereo/per-channel biquad filter rack.
// Supports Parametric and ISO Graphic 10/15/31 modes, composite magnitude/phase
// response evaluation, auto-preamp headroom estimation, and Equalizer APO `.txt` config I/O.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero libm, zero os.
namespace kometa_dsp;

import std;
import .math;
import .biquad;

const EQ_MAX_BANDS:            i64 = 32;
const EQ_MIN_SAMPLE_RATE:      f64 = 8000.0;
const EQ_MAX_SAMPLE_RATE:      f64 = 384000.0;
const EQ_MIN_Q:                f64 = 0.05;
const EQ_MAX_Q:                f64 = 40.0;
const EQ_MIN_GAIN_DB:          f64 = -48.0;
const EQ_MAX_GAIN_DB:          f64 = 48.0;
const EQ_MIN_PREAMP_DB:        f64 = -60.0;
const EQ_MAX_PREAMP_DB:        f64 = 24.0;
const EQ_DEFAULT_Q:            f64 = 0.7071067811865475;
const EQ_GRAPHIC10_Q:          f64 = 1.4142135623730951;
const EQ_GRAPHIC15_Q:          f64 = 2.87;
const EQ_GRAPHIC31_Q:          f64 = 4.318;
const EQ_RESPONSE_GRID_N:      i64 = 64;
const EQ_SAFE_LOUDNESS_TARGET: f64 = -4.0;

const EQ_PRESET_WARM_10:  f64[10] = [2.5, 3.0, 2.0, 0.5, 0.0, -0.5, -1.0, -0.5, 0.5, 0.0];
const EQ_PRESET_VOCAL_10: f64[10] = [-3.0, -2.0, -1.0, 0.5, 2.0, 3.5, 3.0, 1.5, 0.0, -1.0];
const EQ_PRESET_BASS_10:  f64[10] = [6.0, 5.0, 3.5, 1.5, 0.0, 0.0, 0.0, 0.5, 1.0, 1.0];
const EQ_PRESET_RADIO_10: f64[10] = [2.0, 3.0, 1.5, -1.0, 0.0, 1.5, 2.5, 3.0, 2.0, 0.5];

const EQ_ISO_10: f64[10] = [
    31.5, 63.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0,
];

const EQ_ISO_15: f64[15] = [
    25.0, 40.0, 63.0, 100.0, 160.0, 250.0, 400.0, 630.0,
    1000.0, 1600.0, 2500.0, 4000.0, 6300.0, 10000.0, 16000.0,
];

const EQ_ISO_31: f64[31] = [
    20.0, 25.0, 31.5, 40.0, 50.0, 63.0, 80.0, 100.0,
    125.0, 160.0, 200.0, 250.0, 315.0, 400.0, 500.0, 630.0,
    800.0, 1000.0, 1250.0, 1600.0, 2000.0, 2500.0, 3150.0, 4000.0,
    5000.0, 6300.0, 8000.0, 10000.0, 12500.0, 16000.0, 20000.0,
];

// Active editing mode of `EqualizerRack`.
enum EqMode {
    Parametric,
    Graphic10,
    Graphic15,
    Graphic31,
}

// Channel mask for an individual EQ band.
enum EqChannel {
    All,
    Left,
    Right,
}

// Built-in factory EQ presets.
enum EqPresetKind {
    Flat,
    Warm,
    Vocal,
    BassBoost,
    Radio,
}

// Single filter stage inside `EqualizerRack`.
struct EqBand {
    enabled: bool       = true,
    channel: EqChannel  = EqChannel.All,
    kind:    BiquadKind = BiquadKind.Peaking,
    freq_hz: f64        = 1000.0,
    q:       f64        = EQ_GRAPHIC10_Q,
    gain_db: f64        = 0.0,
}

// Stack-fixed, zero-allocation Equalizer APO-style modular biquad filter rack.
struct EqualizerRack {
    sample_rate:     f64              = 48000.0,
    preamp_db:       f64              = 0.0,
    preamp_lin:      f64              = 1.0,
    bypass:          bool             = false,
    mode:            EqMode           = EqMode.Parametric,
    band_count:      i64              = 0,
    bands:           EqBand[32]       = [EqBand { .. }; 32],
    filters:         BiquadStereo[32] = [BiquadStereo { .. }; 32],
    valid:           bool[32]         = [false; 32],
    has_saved_param: bool             = false,
    saved_param_cnt: i64              = 0,
    saved_param_pre: f64              = 0.0,
    saved_param:     EqBand[32]       = [EqBand { .. }; 32],
}

inline fn eq_band_valid(b: const EqBand&, sample_rate: f64) -> bool {
    guard dsp_is_finite(sample_rate) && sample_rate >= EQ_MIN_SAMPLE_RATE && sample_rate <= EQ_MAX_SAMPLE_RATE else {
        return false;
    }
    guard dsp_is_finite(b.freq_hz) && dsp_is_finite(b.q) && dsp_is_finite(b.gain_db) else {
        return false;
    }
    return b.freq_hz > 0.0 && b.freq_hz < 0.5 * sample_rate
        && b.q >= EQ_MIN_Q && b.q <= EQ_MAX_Q
        && b.gain_db >= EQ_MIN_GAIN_DB && b.gain_db <= EQ_MAX_GAIN_DB;
}

fn eq_recompute_slot(r: EqualizerRack&, idx: i64) {
    guard idx >= 0 && idx < EQ_MAX_BANDS else { return; }
    let b = r.bands[idx];
    if !b.enabled || !eq_band_valid(b, r.sample_rate) {
        r.filters[idx].coeffs = BiquadCoeffs { .. };
        r.valid[idx] = false;
        return;
    }
    let coeffs, ok = biquad_design(b.kind, r.sample_rate, b.freq_hz, b.q, b.gain_db);
    r.filters[idx].coeffs = coeffs;
    r.valid[idx] = ok;
}

fn eq_recompute_all(r: EqualizerRack&) {
    let clamped_pre = if dsp_is_finite(r.preamp_db) {
        clamp(r.preamp_db, EQ_MIN_PREAMP_DB, EQ_MAX_PREAMP_DB)
    } else {
        0.0
    };
    r.preamp_db = clamped_pre;
    r.preamp_lin = dsp_db_to_lin(clamped_pre);
    let n = clamp(r.band_count, 0, EQ_MAX_BANDS);
    r.band_count = n;
    guard n >= 0 && n <= EQ_MAX_BANDS else { return; }
    for i in 0..n {
        eq_recompute_slot(r, i);
    }
    for i in n..EQ_MAX_BANDS {
        r.filters[i].coeffs = BiquadCoeffs { .. };
        r.filters[i].reset();
        r.valid[i] = false;
    }
}

fn eq_populate_iso(r: EqualizerRack&, freqs: const f64[:], q: f64) {
    let n = min(freqs.len, EQ_MAX_BANDS);
    guard n >= 0 && n <= freqs.len && n <= EQ_MAX_BANDS else { return; }
    r.band_count = n;
    for i in 0..n {
        let f = freqs[i];
        r.bands[i] = EqBand {
            enabled: f > 0.0 && f < 0.5 * r.sample_rate,
            channel: EqChannel.All,
            kind:    BiquadKind.Peaking,
            freq_hz: f,
            q:       q,
            gain_db: 0.0,
        };
        r.filters[i].reset();
    }
    for i in n..EQ_MAX_BANDS {
        r.bands[i] = EqBand { .. };
    }
    eq_recompute_all(r);
}

fn eq_iso_count(mode: EqMode) -> i64 {
    return match mode {
        Parametric => 0,
        Graphic10 => 10,
        Graphic15 => 15,
        Graphic31 => 31,
    };
}

fn eq_iso_freq(mode: EqMode, idx: i64) -> f64 {
    guard idx >= 0 else { return 0.0; }
    match mode {
        Parametric => { return 0.0; },
        Graphic10 => {
            guard idx < 10 else { return 0.0; }
            return EQ_ISO_10[idx];
        },
        Graphic15 => {
            guard idx < 15 else { return 0.0; }
            return EQ_ISO_15[idx];
        },
        Graphic31 => {
            guard idx < 31 else { return 0.0; }
            return EQ_ISO_31[idx];
        },
    }
}

fn eq_populate_mode_iso(r: EqualizerRack&, mode: EqMode) {
    match mode {
        Parametric => {},
        Graphic10 => { eq_populate_iso(r, EQ_ISO_10[..], EQ_GRAPHIC10_Q); },
        Graphic15 => { eq_populate_iso(r, EQ_ISO_15[..], EQ_GRAPHIC15_Q); },
        Graphic31 => { eq_populate_iso(r, EQ_ISO_31[..], EQ_GRAPHIC31_Q); },
    }
}

// Evaluates piecewise-linear interpolation in log2-frequency space across sorted `(freqs, gains)`.
// Clamps outside `[freqs[0], freqs[count - 1]]` to endpoint gains.
fn eq_interp_log_curve(freqs: const f64[:], gains: const f64[:], count: i64, target_hz: f64) -> f64 {
    guard count > 0 && count <= freqs.len && count <= gains.len else { return 0.0; }
    guard dsp_is_finite(target_hz) && target_hz > 0.0 else { return 0.0; }
    if count == 1 || target_hz <= freqs[0] {
        return clamp(gains[0], EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB);
    }
    let last = count - 1;
    if target_hz >= freqs[last] {
        return clamp(gains[last], EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB);
    }
    let log_t = dsp_log2(target_hz);
    for i in 0..last {
        let f0 = freqs[i];
        let f1 = freqs[i + 1];
        if target_hz >= f0 && target_hz <= f1 {
            let log_0 = dsp_log2(f0);
            let span = dsp_log2(f1) - log_0;
            if !dsp_is_finite(span) || span <= 1e-12 {
                return clamp(gains[i], EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB);
            }
            let t = clamp((log_t - log_0) / span, 0.0, 1.0);
            let g = gains[i] + t * (gains[i + 1] - gains[i]);
            return clamp(g, EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB);
        }
    }
    return clamp(gains[last], EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB);
}

fn eq_save_param_snapshot(r: EqualizerRack&, require_non_empty: bool) {
    let cnt = clamp(r.band_count, 0, EQ_MAX_BANDS);
    guard cnt >= 0 && cnt <= EQ_MAX_BANDS else { return; }
    if require_non_empty && cnt == 0 {
        r.has_saved_param = false;
        r.saved_param_cnt = 0;
        r.saved_param_pre = 0.0;
        return;
    }
    r.saved_param_cnt = cnt;
    r.saved_param_pre = r.preamp_db;
    for i in 0..cnt {
        r.saved_param[i] = r.bands[i];
    }
    r.has_saved_param = true;
}

fn eq_restore_param_snapshot(r: EqualizerRack&) {
    let cnt = clamp(r.saved_param_cnt, 0, EQ_MAX_BANDS);
    guard cnt >= 0 && cnt <= EQ_MAX_BANDS else { return; }
    r.band_count = cnt;
    r.preamp_db = r.saved_param_pre;
    for i in 0..cnt {
        r.bands[i] = r.saved_param[i];
        r.filters[i].reset();
    }
    for i in cnt..EQ_MAX_BANDS {
        r.bands[i] = EqBand { .. };
    }
    r.has_saved_param = false;
    eq_recompute_all(r);
}

// Initializes `r` at `sample_rate` in `mode`. Returns `false` if `sample_rate` is out of bounds.
//
// Example:
//   var rack = kometa_dsp::EqualizerRack { .. };
//   assert(rack.init(48000.0, kometa_dsp::EqMode.Graphic10));
fn init(r: EqualizerRack&, sample_rate: f64, mode: EqMode = EqMode.Parametric) -> bool {
    guard dsp_is_finite(sample_rate) && sample_rate >= EQ_MIN_SAMPLE_RATE && sample_rate <= EQ_MAX_SAMPLE_RATE else {
        return false;
    }
    r.sample_rate = sample_rate;
    r.preamp_db = 0.0;
    r.bypass = false;
    r.band_count = 0;
    r.has_saved_param = false;
    r.saved_param_cnt = 0;
    r.saved_param_pre = 0.0;
    r.set_mode(mode);
    return true;
}

// Updates sample rate and recomputes all filter coefficients while keeping state intact.
fn set_sample_rate(r: EqualizerRack&, sample_rate: f64) -> bool {
    guard dsp_is_finite(sample_rate) && sample_rate >= EQ_MIN_SAMPLE_RATE && sample_rate <= EQ_MAX_SAMPLE_RATE else {
        return false;
    }
    r.sample_rate = sample_rate;
    eq_recompute_all(r);
    return true;
}

// Switches `r` to `mode` while preserving `Parametric` bands across Graphic trips.
// Graphic switches reset band gains to `0.0`; use `switch_mode_preserve_curve` to retain the curve.
fn set_mode(r: EqualizerRack&, mode: EqMode) {
    if r.mode == EqMode.Parametric && mode != EqMode.Parametric {
        eq_save_param_snapshot(r, false);
    }
    let prev_mode = r.mode;
    r.mode = mode;
    if mode == EqMode.Parametric {
        if prev_mode != EqMode.Parametric && r.has_saved_param {
            eq_restore_param_snapshot(r);
        } else {
            eq_recompute_all(r);
        }
    } else {
        eq_populate_mode_iso(r, mode);
    }
}

fn eq_seed_parametric_from_curve(r: EqualizerRack&, active: i64) {
    let seed_kinds: BiquadKind[5] = [
        BiquadKind.LowShelf,
        BiquadKind.Peaking,
        BiquadKind.Peaking,
        BiquadKind.Peaking,
        BiquadKind.HighShelf,
    ];
    let seed_freqs:  f64[5] = [100.0, 250.0, 1000.0, 3500.0, 8000.0];
    let seed_qs:     f64[5] = [EQ_DEFAULT_Q, 0.9, 0.9, 0.9, EQ_DEFAULT_Q];
    let seed_probes: f64[5] = [50.0, 250.0, 1000.0, 3500.0, 12000.0];

    let nyq = 0.5 * r.sample_rate;
    var targets: f64[5] = [0.0; 5];
    for i in 0..5 {
        let probe = min(seed_probes[i], nyq * 0.9);
        if probe > 0.0 && probe < nyq {
            targets[i] = clamp(eq_eval_avg_boost_at(r, active, probe), -24.0, 24.0);
        }
    }

    r.band_count = 5;
    for i in 0..5 {
        let f = seed_freqs[i];
        r.bands[i] = EqBand {
            enabled: f > 0.0 && f < nyq,
            channel: EqChannel.All,
            kind:    seed_kinds[i],
            freq_hz: f,
            q:       seed_qs[i],
            gain_db: 0.0,
        };
        r.filters[i].reset();
    }
    for i in 5..EQ_MAX_BANDS {
        r.bands[i] = EqBand { .. };
    }
    eq_recompute_all(r);

    for _ in 0..5 {
        for i in 0..5 {
            let probe = min(seed_probes[i], nyq * 0.9);
            if r.bands[i].enabled && probe > 0.0 && probe < nyq {
                let cur = eq_eval_avg_boost_at(r, 5, probe);
                r.bands[i].gain_db = clamp(r.bands[i].gain_db + 0.75 * (targets[i] - cur), -24.0, 24.0);
                eq_recompute_slot(r, i);
            }
        }
    }
    eq_recompute_all(r);
}

// Switches `r` to `mode` while preserving the active tonal curve across transitions.
// `Graphic <-> Graphic` interpolates in log-frequency space onto the target ISO centers;
// `Parametric -> Graphic` snapshots Parametric bands and samples composite gain onto ISO bands;
// `Graphic -> Parametric` restores `saved_param` if present or seeds 5 representative stages.
//
// Example:
//   rack.load_preset(kometa_dsp::EqPresetKind.Warm);
//   rack.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic31);
fn switch_mode_preserve_curve(r: EqualizerRack&, mode: EqMode) {
    let prev_mode = r.mode;
    let active = clamp(r.band_count, 0, EQ_MAX_BANDS);
    if prev_mode == mode {
        if mode != EqMode.Parametric && active != eq_iso_count(mode) {
            eq_populate_mode_iso(r, mode);
        } else {
            eq_recompute_all(r);
        }
        return;
    }

    eq_recompute_all(r);

    if mode == EqMode.Parametric {
        r.mode = EqMode.Parametric;
        if r.has_saved_param {
            eq_restore_param_snapshot(r);
        } else {
            eq_seed_parametric_from_curve(r, active);
            r.set_preamp(r.safe_preset_preamp_db());
        }
        return;
    }

    var src_freqs: f64[32] = [0.0; 32];
    var src_gains: f64[32] = [0.0; 32];
    var src_n:     i64     = 0;
    if prev_mode != EqMode.Parametric {
        guard active >= 0 && active <= EQ_MAX_BANDS else { return; }
        for i in 0..active {
            let b = r.bands[i];
            if src_n < EQ_MAX_BANDS && b.enabled && dsp_is_finite(b.freq_hz) && b.freq_hz > 0.0 && dsp_is_finite(b.gain_db) {
                src_freqs[src_n] = b.freq_hz;
                src_gains[src_n] = b.gain_db;
                src_n += 1;
            }
        }
        guard src_n >= 0 && src_n <= EQ_MAX_BANDS else { return; }
        for i in 1..src_n {
            let kf = src_freqs[i];
            let kg = src_gains[i];
            var j = i;
            while j > 0 && j < src_n && src_freqs[j - 1] > kf {
                src_freqs[j] = src_freqs[j - 1];
                src_gains[j] = src_gains[j - 1];
                j -= 1;
            }
            src_freqs[j] = kf;
            src_gains[j] = kg;
        }
    } else {
        eq_save_param_snapshot(r, true);
    }

    var out_gains: f64[32] = [0.0; 32];
    let dst_n = eq_iso_count(mode);
    guard dst_n > 0 && dst_n <= EQ_MAX_BANDS else { return; }
    let nyq = 0.5 * r.sample_rate;
    for i in 0..dst_n {
        let fh = eq_iso_freq(mode, i);
        if fh > 0.0 && fh < nyq {
            if prev_mode == EqMode.Parametric {
                out_gains[i] = clamp(eq_eval_avg_boost_at(r, active, fh), EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB);
            } else {
                out_gains[i] = eq_interp_log_curve(src_freqs[..], src_gains[..], src_n, fh);
            }
        }
    }

    r.mode = mode;
    eq_populate_mode_iso(r, mode);
    let n = clamp(r.band_count, 0, EQ_MAX_BANDS);
    guard n >= 0 && n <= EQ_MAX_BANDS else { return; }
    for i in 0..n {
        if r.bands[i].enabled {
            r.bands[i].gain_db = out_gains[i];
        }
    }
    eq_recompute_all(r);
    r.set_preamp(r.safe_preset_preamp_db());
}

// Zeroes preamp and all active band gains while keeping the current mode and band definitions.
fn flatten(r: EqualizerRack&) {
    r.preamp_db = 0.0;
    let n = clamp(r.band_count, 0, EQ_MAX_BANDS);
    guard n >= 0 && n <= EQ_MAX_BANDS else { return; }
    for i in 0..n {
        r.bands[i].gain_db = 0.0;
        r.filters[i].reset();
    }
    eq_recompute_all(r);
}

fn eq_set_stage(r: EqualizerRack&, idx: i64, kind: BiquadKind, freq_hz: f64, q: f64, gain_db: f64) {
    guard idx >= 0 && idx < EQ_MAX_BANDS else { return; }
    r.bands[idx] = EqBand {
        enabled: freq_hz > 0.0 && freq_hz < 0.5 * r.sample_rate,
        channel: EqChannel.All,
        kind:    kind,
        freq_hz: freq_hz,
        q:       q,
        gain_db: gain_db,
    };
    r.filters[idx].reset();
}

fn eq_load_parametric_preset(r: EqualizerRack&, preset: EqPresetKind) {
    var cnt: i64 = 4;
    match preset {
        Flat => { cnt = 0; },
        Warm => {
            eq_set_stage(r, 0, BiquadKind.LowShelf, 180.0, 0.55, 1.4);
            eq_set_stage(r, 1, BiquadKind.Peaking, 65.0, 0.55, 2.4);
            eq_set_stage(r, 2, BiquadKind.Peaking, 2000.0, 0.65, -1.2);
            eq_set_stage(r, 3, BiquadKind.Peaking, 8000.0, 1.4, 0.55);
        },
        Vocal => {
            eq_set_stage(r, 0, BiquadKind.LowShelf, 130.0, 0.7, -3.1);
            eq_set_stage(r, 1, BiquadKind.Peaking, 1100.0, 0.5, 4.1);
            eq_set_stage(r, 2, BiquadKind.Peaking, 3000.0, 0.85, 1.0);
            eq_set_stage(r, 3, BiquadKind.HighShelf, 10000.0, 0.7, -1.1);
        },
        BassBoost => {
            eq_set_stage(r, 0, BiquadKind.LowShelf, 220.0, 0.55, 4.2);
            eq_set_stage(r, 1, BiquadKind.Peaking, 55.0, 0.65, 2.9);
            eq_set_stage(r, 2, BiquadKind.Peaking, 450.0, 1.2, -0.4);
            eq_set_stage(r, 3, BiquadKind.HighShelf, 5000.0, 0.7, 1.1);
        },
        Radio => {
            cnt = 5;
            eq_set_stage(r, 0, BiquadKind.LowShelf, 100.0, 0.5, 1.6);
            eq_set_stage(r, 1, BiquadKind.Peaking, 63.0, 0.7, 2.2);
            eq_set_stage(r, 2, BiquadKind.Peaking, 270.0, 1.1, -2.0);
            eq_set_stage(r, 3, BiquadKind.Peaking, 3500.0, 0.45, 3.8);
            eq_set_stage(r, 4, BiquadKind.HighShelf, 10000.0, 0.7, 0.4);
        },
    }
    r.band_count = cnt;
    for i in cnt..EQ_MAX_BANDS {
        r.bands[i] = EqBand { .. };
    }
    eq_recompute_all(r);
}

fn eq_apply_graphic_curve_10(r: EqualizerRack&, gains10: const f64[:]) {
    eq_populate_mode_iso(r, r.mode);
    let n = clamp(r.band_count, 0, EQ_MAX_BANDS);
    guard n >= 0 && n <= EQ_MAX_BANDS else { return; }
    for i in 0..n {
        if r.bands[i].enabled {
            r.bands[i].gain_db = if r.mode == EqMode.Graphic10 && i < gains10.len {
                gains10[i]
            } else {
                eq_interp_log_curve(EQ_ISO_10[..], gains10, 10, r.bands[i].freq_hz)
            };
        }
    }
    eq_recompute_all(r);
}

// Loads a factory preset into `r`, adapting to the active `r.mode` (`Parametric`, `Graphic10`,
// `Graphic15`, or `Graphic31`) with peak-safe loudness-balanced preamp headroom.
// `Flat` zeroes gains and preamp while preserving the active mode and band definitions.
fn load_preset(r: EqualizerRack&, preset: EqPresetKind) {
    if preset == EqPresetKind.Flat {
        r.flatten();
        return;
    }
    r.has_saved_param = false;
    r.saved_param_cnt = 0;
    r.saved_param_pre = 0.0;
    if r.mode == EqMode.Parametric {
        eq_load_parametric_preset(r, preset);
    } else {
        match preset {
            Flat => {},
            Warm => { eq_apply_graphic_curve_10(r, EQ_PRESET_WARM_10[..]); },
            Vocal => { eq_apply_graphic_curve_10(r, EQ_PRESET_VOCAL_10[..]); },
            BassBoost => { eq_apply_graphic_curve_10(r, EQ_PRESET_BASS_10[..]); },
            Radio => { eq_apply_graphic_curve_10(r, EQ_PRESET_RADIO_10[..]); },
        }
    }
    r.set_preamp(r.safe_preset_preamp_db());
}

// Sets preamp gain in decibels (`[-60, +24]`).
fn set_preamp(r: EqualizerRack&, db: f64) {
    guard dsp_is_finite(db) else { return; }
    r.preamp_db = clamp(db, EQ_MIN_PREAMP_DB, EQ_MAX_PREAMP_DB);
    r.preamp_lin = dsp_db_to_lin(r.preamp_db);
}

// Enables or disables transparent bypass (`A/B` comparison).
fn set_bypass(r: EqualizerRack&, bypass: bool) {
    r.bypass = bypass;
}

// Resets all biquad delay registers without altering band parameters.
fn reset(r: EqualizerRack&) {
    for i in 0..EQ_MAX_BANDS {
        r.filters[i].reset();
    }
}

// Updates band at `idx`, returning `false` on invalid index or out-of-range parameters.
fn set_band(r: EqualizerRack&, idx: i64, band: EqBand) -> bool {
    guard idx >= 0 && idx < r.band_count && idx < EQ_MAX_BANDS else { return false; }
    guard eq_band_valid(band, r.sample_rate) else { return false; }
    r.bands[idx] = band;
    eq_recompute_slot(r, idx);
    return true;
}

// Appends `band` to `r` and returns its slot index, or `-1` if full or invalid.
fn add_band(r: EqualizerRack&, band: EqBand) -> i64 {
    guard r.band_count >= 0 && r.band_count < EQ_MAX_BANDS else { return -1; }
    guard eq_band_valid(band, r.sample_rate) else { return -1; }
    let idx = r.band_count;
    r.bands[idx] = band;
    r.filters[idx].reset();
    r.band_count = idx + 1;
    eq_recompute_slot(r, idx);
    return idx;
}

// Removes band at `idx` and compacts trailing slots.
fn remove_band(r: EqualizerRack&, idx: i64) -> bool {
    guard idx >= 0 && idx < r.band_count && r.band_count <= EQ_MAX_BANDS else { return false; }
    let last = r.band_count - 1;
    for i in idx..last {
        r.bands[i] = r.bands[i + 1];
        r.filters[i] = r.filters[i + 1];
        r.valid[i] = r.valid[i + 1];
    }
    r.bands[last] = EqBand { .. };
    r.filters[last] = BiquadStereo { .. };
    r.valid[last] = false;
    r.band_count = last;
    return true;
}

// Processes interleaved stereo `f32` samples in place without heap allocations or bounds checks.
checkfree fn process_stereo(r: EqualizerRack&, interleaved_pcm: f32[:]) {
    if r.bypass {
        return;
    }
    let frames = interleaved_pcm.len / 2;
    guard frames > 0 && frames * 2 <= interleaved_pcm.len else {
        return;
    }
    let active = clamp(r.band_count, 0, EQ_MAX_BANDS);
    guard active >= 0 && active <= EQ_MAX_BANDS else {
        return;
    }

    let pre = r.preamp_lin;
    for f in 0..frames {
        let idx = f * 2;
        var l = dsp_sanitize_f32(interleaved_pcm[idx], -1000.0, 1000.0) * (pre as f32);
        var cr = dsp_sanitize_f32(interleaved_pcm[idx + 1], -1000.0, 1000.0) * (pre as f32);

        for b in 0..active {
            if r.valid[b] {
                let ch = r.bands[b].channel;
                if ch == EqChannel.All || ch == EqChannel.Left {
                    l = r.filters[b].coeffs.process_sample(r.filters[b].left, l);
                }
                if ch == EqChannel.All || ch == EqChannel.Right {
                    cr = r.filters[b].coeffs.process_sample(r.filters[b].right, cr);
                }
            }
        }
        interleaved_pcm[idx] = l;
        interleaved_pcm[idx + 1] = cr;
    }
}

inline fn eq_wrap_phase(p: f64) -> f64 {
    return dsp_wrap_pi(p);
}

// Evaluates composite magnitude (`dB`) and wrapped phase (`rad`) for `channel` across `freqs_hz`.
// Returns the peak magnitude (`dB`) observed over valid frequencies.
fn eval_channel_response(
    r:             const EqualizerRack&,
    channel:       EqChannel,
    freqs_hz:      const f32[:],
    out_mag_db:    f32[:],
    out_phase_rad: f32[:],
) -> f64 {
    let n = min(freqs_hz.len, min(out_mag_db.len, out_phase_rad.len));
    guard n > 0 && n <= freqs_hz.len && n <= out_mag_db.len && n <= out_phase_rad.len else {
        return 0.0;
    }

    let active = clamp(r.band_count, 0, EQ_MAX_BANDS);
    var peak_db: f64 = -120.0;

    for i in 0..n {
        let fh: f64 = freqs_hz[i];
        if !dsp_is_finite(fh) || fh <= 0.0 || fh >= 0.5 * r.sample_rate {
            out_mag_db[i] = 0.0;
            out_phase_rad[i] = 0.0;
            continue;
        }
        var total_db:    f64 = r.preamp_db;
        var total_phase: f64 = 0.0;
        if channel == EqChannel.All {
            var l_db: f64 = r.preamp_db;
            var r_db: f64 = r.preamp_db;
            var l_ph: f64 = 0.0;
            var r_ph: f64 = 0.0;
            for b in 0..active {
                if !r.valid[b] {
                    continue;
                }
                let mag, ph = r.filters[b].coeffs.frequency_response(r.sample_rate, fh);
                let db = dsp_lin_to_db(mag);
                let bch = r.bands[b].channel;
                if bch == EqChannel.All || bch == EqChannel.Left {
                    l_db += db;
                    l_ph += ph;
                }
                if bch == EqChannel.All || bch == EqChannel.Right {
                    r_db += db;
                    r_ph += ph;
                }
            }
            total_db = max(l_db, r_db);
            total_phase = if l_db >= r_db { l_ph } else { r_ph };
        } else {
            for b in 0..active {
                if !r.valid[b] {
                    continue;
                }
                let bch = r.bands[b].channel;
                if bch == EqChannel.All || bch == channel {
                    let mag, ph = r.filters[b].coeffs.frequency_response(r.sample_rate, fh);
                    total_db += dsp_lin_to_db(mag);
                    total_phase += ph;
                }
            }
        }
        out_mag_db[i] = total_db as f32;
        out_phase_rad[i] = eq_wrap_phase(total_phase) as f32;
        if total_db > peak_db {
            peak_db = total_db;
        }
    }
    return peak_db;
}

// Evaluates composite frequency response (defaulting to combined `All` view) across `freqs_hz`.
// Returns `peak_gain_db`.
fn eval_response(
    r:             const EqualizerRack&,
    freqs_hz:      const f32[:],
    out_mag_db:    f32[:],
    out_phase_rad: f32[:],
) -> f64 {
    return eval_channel_response(r, EqChannel.All, freqs_hz, out_mag_db, out_phase_rad);
}

fn eq_eval_lr_db(r: const EqualizerRack&, active: i64, fh: f64) -> f64, f64 {
    guard active >= 0 && active <= EQ_MAX_BANDS else { return 0.0, 0.0; }
    var l_db: f64 = 0.0;
    var r_db: f64 = 0.0;
    for b in 0..active {
        if !r.valid[b] {
            continue;
        }
        let db = r.filters[b].coeffs.magnitude_db(r.sample_rate, fh);
        let ch = r.bands[b].channel;
        if ch == EqChannel.All || ch == EqChannel.Left {
            l_db += db;
        }
        if ch == EqChannel.All || ch == EqChannel.Right {
            r_db += db;
        }
    }
    return l_db, r_db;
}

inline fn eq_eval_lr_boost_at(r: const EqualizerRack&, active: i64, fh: f64) -> f64 {
    let l_db, r_db = eq_eval_lr_db(r, active, fh);
    return max(l_db, r_db);
}

inline fn eq_eval_avg_boost_at(r: const EqualizerRack&, active: i64, fh: f64) -> f64 {
    let l_db, r_db = eq_eval_lr_db(r, active, fh);
    return 0.5 * (l_db + r_db);
}

fn eq_eval_headroom(r: const EqualizerRack&, compute_k: bool) -> f64, f64 {
    let active = clamp(r.band_count, 0, EQ_MAX_BANDS);
    guard active >= 0 && active <= EQ_MAX_BANDS else { return 0.0, 0.0; }
    let nyq = 0.5 * r.sample_rate;
    let hi_hz = min(20000.0, nyq * 0.99);
    let lo_hz = 20.0;
    guard dsp_is_finite(r.sample_rate) && hi_hz > lo_hz else { return 0.0, 0.0; }

    var k_pre = BiquadCoeffs { .. };
    var k_rlb = BiquadCoeffs { .. };
    var use_k = false;
    if compute_k {
        let kp, pre_ok = biquad_itu_k_pre(r.sample_rate);
        let kr, rlb_ok = biquad_itu_k_rlb(r.sample_rate);
        k_pre = kp;
        k_rlb = kr;
        use_k = pre_ok && rlb_ok;
    }

    let log_lo = dsp_log2(lo_hz);
    let log_span = dsp_log2(hi_hz) - log_lo;
    var max_boost: f64 = 0.0;
    var w_sum:     f64 = 0.0;
    var wg_sum:    f64 = 0.0;

    for i in 0..EQ_RESPONSE_GRID_N {
        let t:  f64 = (i as f64) / (EQ_RESPONSE_GRID_N - 1);
        let fh: f64 = dsp_exp2(log_lo + log_span * t);
        let b_db = eq_eval_lr_boost_at(r, active, fh);
        if b_db > max_boost { max_boost = b_db; }

        if compute_k {
            var w: f64 = 1.0;
            if use_k {
                let m_pre, _ = k_pre.frequency_response(r.sample_rate, fh);
                let m_rlb, _ = k_rlb.frequency_response(r.sample_rate, fh);
                let m_tot = m_pre * m_rlb;
                w = m_tot * m_tot;
            }
            let lin_g = dsp_db_to_lin(clamp(b_db, EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB));
            w_sum += w;
            wg_sum += w * lin_g * lin_g;
        }
    }
    for b in 0..active {
        if r.valid[b] {
            let b_db = eq_eval_lr_boost_at(r, active, r.bands[b].freq_hz);
            if b_db > max_boost { max_boost = b_db; }
        }
    }

    let rec_pre = if max_boost > 0.0 { clamp(-max_boost, EQ_MIN_PREAMP_DB, 0.0) } else { 0.0 };
    if !compute_k || w_sum <= 0.0 || wg_sum <= 0.0 {
        return rec_pre, 0.0;
    }
    return rec_pre, dsp_lin_to_db(dsp_sqrt(wg_sum / w_sum));
}

// Estimates the safe preamp offset (`<= 0.0` dB) needed so neither L nor R exceeds 0 dB peak gain.
fn recommended_preamp_db(r: const EqualizerRack&) -> f64 {
    let rec_pre, _ = eq_eval_headroom(r, false);
    return rec_pre;
}

// Estimates a safe preamp offset (`<= 0.0` dB) combining 0 dB peak headroom with a
// mild K-weighted perceptual loudness trim so preset/mode switches avoid volume spikes.
//
// Example:
//   rack.load_preset(kometa_dsp::EqPresetKind.Vocal);
//   assert(rack.safe_preset_preamp_db() <= rack.recommended_preamp_db());
fn safe_preset_preamp_db(r: const EqualizerRack&) -> f64 {
    let rec_pre, k_eq_db = eq_eval_headroom(r, true);
    let k_after = k_eq_db + rec_pre;
    let trim = clamp(k_after - EQ_SAFE_LOUDNESS_TARGET, 0.0, max(0.0, k_eq_db));
    return clamp(rec_pre - trim, EQ_MIN_PREAMP_DB, 0.0);
}

// ---- Equalizer APO .txt parser & formatter (freestanding, 0 heap) ----------

inline fn eq_is_space(c: u8) -> bool {
    return c == ' ' || c == '\t' || c == '\r';
}

inline fn eq_ascii_upper(c: u8) -> u8 {
    return if c >= 'a' && c <= 'z' { c - 32 } else { c };
}

fn eq_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for i in 0..a.len {
        if eq_ascii_upper(a[i]) != eq_ascii_upper(b[i]) {
            return false;
        }
    }
    return true;
}

fn eq_trim(s: const u8[:]) -> const u8[:] {
    var lo: i64 = 0;
    var hi: i64 = s.len;
    while lo < hi && eq_is_space(s[lo]) { lo += 1; }
    while hi > lo && eq_is_space(s[hi - 1]) { hi -= 1; }
    return s[lo..hi];
}

fn eq_next_token(s: const u8[:], pos: i64&) -> const u8[:] {
    let n = s.len;
    while pos < n && eq_is_space(s[pos]) { pos += 1; }
    let start = pos;
    while pos < n && !eq_is_space(s[pos]) { pos += 1; }
    return s[start..pos];
}

fn eq_parse_f64(s: const u8[:]) -> f64, bool {
    let n = s.len;
    guard n > 0 else { return 0.0, false; }
    var i:    i64 = 0;
    var sign: f64 = 1.0;
    if s[i] == '-' {
        sign = -1.0;
        i += 1;
    } else if s[i] == '+' {
        i += 1;
    }
    guard i < n else { return 0.0, false; }

    var int_part:  f64  = 0.0;
    var frac_part: f64  = 0.0;
    var frac_div:  f64  = 1.0;
    var saw_digit: bool = false;
    var saw_dot:   bool = false;

    for idx in i..n {
        let ch = s[idx];
        if ch >= '0' && ch <= '9' {
            saw_digit = true;
            let d: f64 = ch - '0';
            if !saw_dot {
                int_part = int_part * 10.0 + d;
            } else if frac_div < 1e12 {
                frac_div *= 10.0;
                frac_part += d / frac_div;
            }
        } else if ch == '.' && !saw_dot {
            saw_dot = true;
        } else {
            return 0.0, false;
        }
    }
    guard saw_digit else { return 0.0, false; }
    let v = sign * (int_part + frac_part);
    guard dsp_is_finite(v) else { return 0.0, false; }
    return v, true;
}

fn eq_parse_kind(tok: const u8[:]) -> BiquadKind, bool {
    if eq_eq_ci(tok, "PK") || eq_eq_ci(tok, "PEAKING") { return BiquadKind.Peaking, true; }
    if eq_eq_ci(tok, "LS") || eq_eq_ci(tok, "LSC") { return BiquadKind.LowShelf, true; }
    if eq_eq_ci(tok, "HS") || eq_eq_ci(tok, "HSC") { return BiquadKind.HighShelf, true; }
    if eq_eq_ci(tok, "LP") || eq_eq_ci(tok, "LPQ") { return BiquadKind.Lowpass, true; }
    if eq_eq_ci(tok, "HP") || eq_eq_ci(tok, "HPQ") { return BiquadKind.Highpass, true; }
    if eq_eq_ci(tok, "BP") { return BiquadKind.Bandpass, true; }
    if eq_eq_ci(tok, "NO") { return BiquadKind.Notch, true; }
    if eq_eq_ci(tok, "AP") { return BiquadKind.Allpass, true; }
    return BiquadKind.Peaking, false;
}

fn eq_parse_filter_line(line: const u8[:], cur_ch: EqChannel) -> EqBand, bool {
    // Expected after "Filter" [<n>] ":": ON|OFF <KIND> Fc <hz> [Hz] [Gain <db> [dB]] [Q <q>]
    var colon: i64 = -1;
    for i in 0..line.len {
        if line[i] == ':' {
            colon = i;
            break;
        }
    }
    guard colon > 0 else { return EqBand { .. }, false; }
    var pos = colon + 1;

    let state_tok = eq_next_token(line, pos);
    var enabled = true;
    if eq_eq_ci(state_tok, "ON") {
        enabled = true;
    } else if eq_eq_ci(state_tok, "OFF") {
        enabled = false;
    } else {
        return EqBand { .. }, false;
    }

    let kind_tok = eq_next_token(line, pos);
    let kind, kind_ok = eq_parse_kind(kind_tok);
    guard kind_ok else { return EqBand { .. }, false; }

    var band = EqBand {
        enabled: enabled,
        channel: cur_ch,
        kind:    kind,
        freq_hz: 0.0,
        q:       EQ_DEFAULT_Q,
        gain_db: 0.0,
    };
    var saw_fc = false;
    let line_len = line.len;

    while pos < line_len {
        let key = eq_next_token(line, pos);
        if key.len == 0 {
            break;
        }
        if eq_eq_ci(key, "FC") {
            let val_tok = eq_next_token(line, pos);
            let hz, ok = eq_parse_f64(val_tok);
            guard ok else { return EqBand { .. }, false; }
            band.freq_hz = hz;
            saw_fc = true;
            let saved = pos;
            let unit = eq_next_token(line, pos);
            if !eq_eq_ci(unit, "HZ") {
                pos = saved;
            }
        } else if eq_eq_ci(key, "GAIN") {
            let val_tok = eq_next_token(line, pos);
            let db, ok = eq_parse_f64(val_tok);
            guard ok else { return EqBand { .. }, false; }
            band.gain_db = db;
            let saved = pos;
            let unit = eq_next_token(line, pos);
            if !eq_eq_ci(unit, "DB") {
                pos = saved;
            }
        } else if eq_eq_ci(key, "Q") {
            let val_tok = eq_next_token(line, pos);
            let qv, ok = eq_parse_f64(val_tok);
            guard ok else { return EqBand { .. }, false; }
            band.q = qv;
        } else {
            return EqBand { .. }, false;
        }
    }

    guard saw_fc else { return EqBand { .. }, false; }
    return band, true;
}

// Parses an Equalizer APO `.txt` filter configuration (`Preamp:`, `Channel:`, `Filter:`) into `r`.
// Fails closed without modifying `r` on any invalid or out-of-Nyquist directive.
//
// Example:
//   assert(rack.parse_apo_config("Preamp: -3.0 dB\nFilter 1: ON PK Fc 1000 Hz Gain 3.0 dB Q 1.41\n"));
fn parse_apo_config(r: EqualizerRack&, text: const u8[:]) -> bool {
    var tmp = EqualizerRack {
        sample_rate: r.sample_rate,
        mode:        EqMode.Parametric,
        ..
    };
    var cur_ch = EqChannel.All;
    var pos: i64 = 0;
    let text_len = text.len;

    while pos < text_len {
        var end = pos;
        while end < text_len && text[end] != '\n' { end += 1; }
        let line = eq_trim(text[pos..end]);
        pos = if end < text_len { end + 1 } else { end };

        if line.len == 0 || line[0] == '#' {
            continue;
        }
        var lpos: i64 = 0;
        let head = eq_next_token(line, lpos);
        if eq_eq_ci(head, "PREAMP:") {
            let val_tok = eq_next_token(line, lpos);
            let db, ok = eq_parse_f64(val_tok);
            guard ok && db >= EQ_MIN_PREAMP_DB && db <= EQ_MAX_PREAMP_DB else { return false; }
            let unit = eq_next_token(line, lpos);
            if unit.len > 0 && !eq_eq_ci(unit, "DB") {
                return false;
            }
            let extra = eq_next_token(line, lpos);
            guard extra.len == 0 else { return false; }
            tmp.preamp_db = db;
        } else if eq_eq_ci(head, "CHANNEL:") {
            let c1 = eq_next_token(line, lpos);
            let c2 = eq_next_token(line, lpos);
            let c3 = eq_next_token(line, lpos);
            guard c1.len > 0 && c3.len == 0 else { return false; }
            if c2.len == 0 {
                if eq_eq_ci(c1, "ALL") {
                    cur_ch = EqChannel.All;
                } else if eq_eq_ci(c1, "L") || eq_eq_ci(c1, "1") {
                    cur_ch = EqChannel.Left;
                } else if eq_eq_ci(c1, "R") || eq_eq_ci(c1, "2") {
                    cur_ch = EqChannel.Right;
                } else {
                    return false;
                }
            } else {
                let both_lr = (eq_eq_ci(c1, "L") && eq_eq_ci(c2, "R"))
                    || (eq_eq_ci(c1, "1") && eq_eq_ci(c2, "2"));
                guard both_lr else { return false; }
                cur_ch = EqChannel.All;
            }
        } else if eq_eq_ci(head, "FILTER") || eq_eq_ci(head, "FILTER:") {
            let band, ok = eq_parse_filter_line(line, cur_ch);
            guard ok else { return false; }
            guard tmp.add_band(band) >= 0 else { return false; }
        } else {
            return false;
        }
    }

    eq_recompute_all(tmp);
    r = tmp;
    return true;
}

fn eq_buf_write_bytes(out: u8[:], pos: i64&, src: const u8[:]) -> bool {
    guard pos >= 0 && pos + src.len <= out.len else { return false; }
    for i in 0..src.len {
        out[pos + i] = src[i];
    }
    pos += src.len;
    return true;
}

fn eq_buf_write_u64(out: u8[:], pos: i64&, val: u64) -> bool {
    var tmp: u8[24] = [0; 24];
    var len: i64    = 0;
    var v = val;
    if v == 0 {
        return eq_buf_write_bytes(out, pos, "0");
    }
    while v > 0 && len < 24 {
        tmp[len] = ('0' + (v % 10)) as u8;
        v /= 10;
        len += 1;
    }
    guard pos + len <= out.len else { return false; }
    for i in 0..len {
        out[pos + i] = tmp[len - 1 - i];
    }
    pos += len;
    return true;
}

fn eq_buf_write_f64_4(out: u8[:], pos: i64&, val: f64) -> bool {
    guard dsp_is_finite(val) else { return false; }
    var v = val;
    if v < 0.0 {
        guard eq_buf_write_bytes(out, pos, "-") else { return false; }
        v = -v;
    }
    v = min(v, 1e12);
    let scaled: u64 = (v * 10000.0 + 0.5) as! u64;
    let whole:  u64 = scaled / 10000;
    let frac:   u64 = scaled % 10000;
    guard eq_buf_write_u64(out, pos, whole) else { return false; }
    guard eq_buf_write_bytes(out, pos, ".") else { return false; }
    if frac < 1000 { guard eq_buf_write_bytes(out, pos, "0") else { return false; } }
    if frac < 100 { guard eq_buf_write_bytes(out, pos, "0") else { return false; } }
    if frac < 10 { guard eq_buf_write_bytes(out, pos, "0") else { return false; } }
    return eq_buf_write_u64(out, pos, frac);
}

fn eq_kind_code(k: BiquadKind) -> const u8[:] {
    match k {
        Lowpass => { return "LP"; },
        Highpass => { return "HP"; },
        Bandpass => { return "BP"; },
        LowShelf => { return "LS"; },
        HighShelf => { return "HS"; },
        Peaking => { return "PK"; },
        Notch => { return "NO"; },
        Allpass => { return "AP"; },
    }
}

// Serializes `r` in Equalizer APO `.txt` format into caller-owned `out`.
// Returns `(bytes_written, ok)`.
fn format_apo_config(r: const EqualizerRack&, out: u8[:]) -> i64, bool {
    var pos: i64 = 0;
    guard eq_buf_write_bytes(out, pos, "Preamp: ") else { return 0, false; }
    guard eq_buf_write_f64_4(out, pos, r.preamp_db) else { return 0, false; }
    guard eq_buf_write_bytes(out, pos, " dB\n") else { return 0, false; }

    var cur_ch = EqChannel.All;
    let n = clamp(r.band_count, 0, EQ_MAX_BANDS);
    for i in 0..n {
        let b = r.bands[i];
        if b.channel != cur_ch {
            cur_ch = b.channel;
            let ch_line = match cur_ch {
                All => "Channel: ALL\n",
                Left => "Channel: L\n",
                Right => "Channel: R\n",
            };
            guard eq_buf_write_bytes(out, pos, ch_line) else { return 0, false; }
        }
        guard eq_buf_write_bytes(out, pos, "Filter ") else { return 0, false; }
        guard eq_buf_write_u64(out, pos, (i + 1) as u64) else { return 0, false; }
        guard eq_buf_write_bytes(out, pos, if b.enabled { ": ON " } else { ": OFF " }) else { return 0, false; }
        guard eq_buf_write_bytes(out, pos, eq_kind_code(b.kind)) else { return 0, false; }
        guard eq_buf_write_bytes(out, pos, " Fc ") else { return 0, false; }
        guard eq_buf_write_f64_4(out, pos, b.freq_hz) else { return 0, false; }
        guard eq_buf_write_bytes(out, pos, " Hz Gain ") else { return 0, false; }
        guard eq_buf_write_f64_4(out, pos, b.gain_db) else { return 0, false; }
        guard eq_buf_write_bytes(out, pos, " dB Q ") else { return 0, false; }
        guard eq_buf_write_f64_4(out, pos, b.q) else { return 0, false; }
        guard eq_buf_write_bytes(out, pos, "\n") else { return 0, false; }
    }
    return pos, true;
}
