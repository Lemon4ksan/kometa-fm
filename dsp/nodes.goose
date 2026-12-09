// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation Web Audio DSP processing nodes (`x86_64`, `arm64`, `wasm32`):
//   - `CompressorStereo` / `CompressorConfig` (`DynamicsCompressorNode`)
//   - `DelayLine` / `StereoDelayLine` (`DelayNode`, linear & cubic fractional delay)
//   - `StereoPanner` (`StereoPannerNode`, equal-power cos/sin pan law)
//   - `WaveShaper` (`WaveShaperNode`, interpolated curve + 2x/4x oversampling)
//   - `IirFilter` / `IirCoeffs` (`IIRFilterNode`, order up to 20 + frequency response)
//   - `AudioParamStepper` (`AudioParam` sample-accurate automation over 128-frame blocks)
namespace kometa_dsp;

import std;
import .math;
import .biquad;

// ---- Constants --------------------------------------------------------------

const COMP_MIN_THRESHOLD_DB: f64 = -100.0;
const COMP_MAX_THRESHOLD_DB: f64 = 0.0;
const COMP_MIN_KNEE_DB:      f64 = 0.0;
const COMP_MAX_KNEE_DB:      f64 = 40.0;
const COMP_MIN_RATIO:        f64 = 1.0;
const COMP_MAX_RATIO:        f64 = 20.0;
const COMP_MIN_TIME_S:       f64 = 0.0;
const COMP_MAX_TIME_S:       f64 = 1.0;
const COMP_MIN_SAMPLE_RATE:  f64 = 1.0;
const COMP_MAX_SAMPLE_RATE:  f64 = 768000.0;
const COMP_RELEASE_ZERO_EPS: f64 = -1e-9;

// Power-of-two ring capacity for `DelayLine` / `StereoDelayLine` (~2.73 s at 48 kHz).
const DELAY_LINE_CAP:        i64 = 131072;
const DELAY_MAX_USABLE_SAMP: i64 = 131068;

// 4th-order Butterworth Q factors (cascaded 2nd-order sections) for 2x/4x WaveShaper anti-aliasing.
const WS_BUTTER_Q1:     f64 = 1.3065629648763766;
const WS_BUTTER_Q2:     f64 = 0.5411961001461970;
const WS_NORM_FC_X2:    f64 = 0.215;
const WS_NORM_FC_X4:    f64 = 0.1075;
const WS_MAX_CURVE_LEN: i64 = 4096;

// Maximum IIR filter tap count (21 taps = up to 20th-order Direct Form II Transposed).
const IIR_MAX_COEFFS:   i64 = 21;
const IIR_MAX_ORDER:    i64 = 20;
const IIR_MIN_A0_EPS:   f64 = 1e-18;
const IIR_MIN_DEN2_EPS: f64 = 1e-24;
const IIR_DENORMAL_EPS: f64 = 1e-24;
const IIR_MAX_GAIN_DB:  f64 = 120.0;

// AudioParam automation limits and standard Web Audio render quantum size.
const AUDIO_PARAM_BLOCK_FRAMES:     i64 = 128;
const AUDIO_PARAM_MAX_EVENTS:       i64 = 64;
const AUDIO_PARAM_MAX_CURVE_POINTS: i64 = 2048;

// ---- Shared Helpers ---------------------------------------------------------

inline fn nodes_finite_f32(x: f32) -> f32 {
    return if dsp_is_finite_f32(x) { x } else { 0.0 };
}

inline fn nodes_finite_f64(x: f64, fallback: f64 = 0.0) -> f64 {
    return if dsp_is_finite(x) { x } else { fallback };
}

inline fn nodes_qnan_f32() -> f32 {
    var zero: f32 = 0.0;
    return zero / zero;
}

// Evaluates `BiquadCoeffs.frequency_response` across `freqs` into `out_mag` and `out_phase`.
// Writes `NaN` into output slots whose frequencies fall outside `[0, 0.5 * sample_rate]`,
// matching Web Audio `BiquadFilterNode.getFrequencyResponse`.
//
// Example:
//   assert(kometa_dsp::biquad_frequency_response_batch(coeffs, 48000.0, freqs, mags, phases));
checkfree fn biquad_frequency_response_batch(
    c:           const BiquadCoeffs&,
    sample_rate: f64,
    freqs:       const f32[:],
    out_mag:     f32[:],
    out_phase:   f32[:],
) -> bool {
    let n = min(freqs.len, min(out_mag.len, out_phase.len));
    guard n > 0 && n <= freqs.len && n <= out_mag.len && n <= out_phase.len
        && dsp_is_finite(sample_rate) && sample_rate > 0.0
    else {
        return false;
    }
    let coeffs_ok = dsp_is_finite(c.b0)
        && dsp_is_finite(c.b1)
        && dsp_is_finite(c.b2)
        && dsp_is_finite(c.a1)
        && dsp_is_finite(c.a2);
    let qnan = nodes_qnan_f32();
    let nyq = 0.5 * sample_rate;
    for i in 0..n {
        let fh: f64 = freqs[i];
        if coeffs_ok && dsp_is_finite(fh) && fh >= 0.0 && fh <= nyq {
            let mg, ph = c.frequency_response(sample_rate, fh);
            out_mag[i] = mg as f32;
            out_phase[i] = ph as f32;
        } else {
            out_mag[i] = qnan;
            out_phase[i] = qnan;
        }
    }
    return coeffs_ok;
}

// ---- 1. DynamicsCompressorNode (`CompressorConfig` / `CompressorStereo`) ----

// Configuration parameters for `CompressorStereo` matching Web Audio `DynamicsCompressorNode`.
struct CompressorConfig {
    sample_rate:  f64 = 48000.0,
    threshold_db: f64 = -24.0,
    knee_db:      f64 = 30.0,
    ratio:        f64 = 12.0,
    attack_s:     f64 = 0.003,
    release_s:    f64 = 0.25,
}

// Stereo-linked soft-knee dynamics compressor with zero-libm attack/release ballistics
// and `reduction_db` telemetry (`<= 0.0` dB).
struct CompressorStereo {
    config:        CompressorConfig = CompressorConfig { .. },
    attack_coeff:  f64              = 0.0,
    release_coeff: f64              = 0.0,
    gain_db:       f64              = 0.0,
    reduction_db:  f64              = 0.0,
    initialized:   bool             = false,
}

fn compressor_validate_config(cfg: const CompressorConfig&) -> CompressorConfig, bool {
    let ok = dsp_is_finite(cfg.sample_rate)
        && dsp_is_finite(cfg.threshold_db)
        && dsp_is_finite(cfg.knee_db)
        && dsp_is_finite(cfg.ratio)
        && dsp_is_finite(cfg.attack_s)
        && dsp_is_finite(cfg.release_s)
        && cfg.sample_rate >= COMP_MIN_SAMPLE_RATE
        && cfg.sample_rate <= COMP_MAX_SAMPLE_RATE;
    guard ok else {
        return CompressorConfig { .. }, false;
    }
    return CompressorConfig {
        sample_rate:  cfg.sample_rate,
        threshold_db: clamp(cfg.threshold_db, COMP_MIN_THRESHOLD_DB, COMP_MAX_THRESHOLD_DB),
        knee_db:      clamp(cfg.knee_db, COMP_MIN_KNEE_DB, COMP_MAX_KNEE_DB),
        ratio:        clamp(cfg.ratio, COMP_MIN_RATIO, COMP_MAX_RATIO),
        attack_s:     clamp(cfg.attack_s, COMP_MIN_TIME_S, COMP_MAX_TIME_S),
        release_s:    clamp(cfg.release_s, COMP_MIN_TIME_S, COMP_MAX_TIME_S),
    }, true;
}

inline fn compressor_time_coeff(time_s: f64, sample_rate: f64) -> f64 {
    if time_s <= 0.0 || sample_rate <= 0.0 {
        return 0.0;
    }
    return dsp_exp2(-DSP_INV_LN2 / (time_s * sample_rate));
}

// Evaluates the C1-continuous soft-knee gain computer in dB (`<= 0.0`).
fn compressor_gain_computer_db(in_db: f64, threshold_db: f64, knee_db: f64, ratio: f64) -> f64 {
    let slope = (1.0 / ratio) - 1.0;
    let over = in_db - threshold_db;
    if knee_db <= 0.0 {
        return if over > 0.0 { slope * over } else { 0.0 };
    }
    if 2.0 * over < -knee_db {
        return 0.0;
    }
    if 2.0 * over > knee_db {
        return slope * over;
    }
    let delta = over + 0.5 * knee_db;
    return slope * (delta * delta) / (2.0 * knee_db);
}

// Initializes a stereo-linked soft-knee `CompressorStereo` from `cfg`.
//
// Example:
//   var comp, ok = kometa_dsp::compressor_init(kometa_dsp::CompressorConfig { .. });
//   assert(ok);
fn compressor_init(cfg: CompressorConfig) -> CompressorStereo, bool {
    let clean, ok = compressor_validate_config(cfg);
    guard ok else {
        return CompressorStereo { .. }, false;
    }
    return CompressorStereo {
        config:        clean,
        attack_coeff:  compressor_time_coeff(clean.attack_s, clean.sample_rate),
        release_coeff: compressor_time_coeff(clean.release_s, clean.sample_rate),
        gain_db:       0.0,
        reduction_db:  0.0,
        initialized:   true,
    }, true;
}

// Updates compressor configuration without resetting envelope state for click-free automation.
fn set_config(c: CompressorStereo&, cfg: CompressorConfig) -> bool {
    let clean, ok = compressor_validate_config(cfg);
    guard ok else {
        return false;
    }
    c.config = clean;
    c.attack_coeff = compressor_time_coeff(clean.attack_s, clean.sample_rate);
    c.release_coeff = compressor_time_coeff(clean.release_s, clean.sample_rate);
    c.initialized = true;
    return true;
}

// Clears envelope detector and reduction telemetry back to `0.0` dB.
fn reset(c: CompressorStereo&) {
    c.gain_db = 0.0;
    c.reduction_db = 0.0;
}

// Returns the current gain reduction telemetry in decibels (`<= 0.0`, `0.0` when uncompressed).
inline fn reduction(c: const CompressorStereo&) -> f64 {
    return c.reduction_db;
}

inline fn compressor_step_detector(c: CompressorStereo&, peak_abs: f64) -> f64 {
    if !dsp_is_finite(c.gain_db) || c.gain_db > 0.0 {
        c.gain_db = 0.0;
    }
    let in_db = dsp_lin_to_db(peak_abs);
    let target_db = compressor_gain_computer_db(
        in_db,
        c.config.threshold_db,
        c.config.knee_db,
        c.config.ratio,
    );
    let coeff = if target_db < c.gain_db { c.attack_coeff } else { c.release_coeff };
    var next_db = coeff * c.gain_db + (1.0 - coeff) * target_db;
    if !dsp_is_finite(next_db) || next_db > 0.0 || (target_db == 0.0 && next_db > COMP_RELEASE_ZERO_EPS) {
        next_db = 0.0;
    }
    c.gain_db = next_db;
    c.reduction_db = next_db;
    return dsp_db_to_lin(next_db);
}

// Processes one mono `f32` sample through the compressor.
inline fn process_sample_mono(c: CompressorStereo&, x: f32) -> f32 {
    let cx = nodes_finite_f32(x);
    guard c.initialized else { return cx; }
    let mag: f64 = if cx < 0.0 { -cx } else { cx };
    let gain = compressor_step_detector(c, mag);
    let out = (cx * gain) as f32;
    return nodes_finite_f32(out);
}

struct NodesStereoF32 {
    l: f32 = 0.0,
    r: f32 = 0.0,
}

inline fn compressor_step_stereo_pair(c: CompressorStereo&, l: f32, r: f32) -> NodesStereoF32 {
    let cl = nodes_finite_f32(l);
    let cr = nodes_finite_f32(r);
    guard c.initialized else { return NodesStereoF32 { l: cl, r: cr }; }
    let al: f64 = if cl < 0.0 { -cl } else { cl };
    let ar: f64 = if cr < 0.0 { -cr } else { cr };
    let gain = compressor_step_detector(c, max(al, ar));
    return NodesStereoF32 {
        l: nodes_finite_f32((cl * gain) as f32),
        r: nodes_finite_f32((cr * gain) as f32),
    };
}

// Processes one linked stereo `(left, right)` sample pair through the compressor.
fn process_sample_stereo(c: CompressorStereo&, l: f32, r: f32) -> f32, f32 {
    let out = compressor_step_stereo_pair(c, l, r);
    return out.l, out.r;
}

// Compresses a mono `f32` audio buffer in place without bounds checks.
checkfree fn process_mono(c: CompressorStereo&, buf: f32[:]) {
    for i in 0..buf.len {
        buf[i] = c.process_sample_mono(buf[i]);
    }
}

// Compresses an interleaved stereo `f32` buffer (`L, R, ...`) in place.
// Any trailing unpaired sample is left untouched.
checkfree fn process_stereo(c: CompressorStereo&, interleaved: f32[:]) {
    let frames = interleaved.len / 2;
    guard frames > 0 && frames * 2 <= interleaved.len else {
        return;
    }
    for f in 0..frames {
        let idx = f * 2;
        let out = compressor_step_stereo_pair(c, interleaved[idx], interleaved[idx + 1]);
        interleaved[idx] = out.l;
        interleaved[idx + 1] = out.r;
    }
}

// Compresses planar stereo `left` and `right` buffers in place.
checkfree fn process_planar(c: CompressorStereo&, left: f32[:], right: f32[:]) {
    let frames = min(left.len, right.len);
    guard frames > 0 && frames <= left.len && frames <= right.len else { return; }
    for f in 0..frames {
        let out = compressor_step_stereo_pair(c, left[f], right[f]);
        left[f] = out.l;
        right[f] = out.r;
    }
}

// ---- 2. DelayNode (`DelayLine` / `StereoDelayLine`) -------------------------

// Fractional-sample delay interpolation mode.
enum DelayInterp {
    Linear,
    Cubic,
}

// Plain delay metadata shared by `DelayLine` and `StereoDelayLine`.
struct DelayState {
    sample_rate:       f64         = 48000.0,
    max_delay_s:       f64         = 1.0,
    max_delay_samples: f64         = 48000.0,
    write_pos:         i64         = 0,
    interp:            DelayInterp = DelayInterp.Linear,
    initialized:       bool        = false,
}

// Root-owned mono fractional delay line (`DELAY_LINE_CAP` = 131072 samples, zero data stacks).
root struct DelayLine {
    state: DelayState  = DelayState { .. },
    buf:   f32[131072] = [0.0; 131072],
}

// Root-owned stereo fractional delay line (`DELAY_LINE_CAP` = 131072 samples/ch, zero data stacks).
root struct StereoDelayLine {
    state: DelayState  = DelayState { .. },
    buf_l: f32[131072] = [0.0; 131072],
    buf_r: f32[131072] = [0.0; 131072],
}

// Returns the maximum supported delay time in seconds for `sample_rate`.
inline fn delay_max_seconds(sample_rate: f64) -> f64 {
    guard dsp_is_finite(sample_rate) && sample_rate > 0.0 else {
        return 0.0;
    }
    return DELAY_MAX_USABLE_SAMP / sample_rate;
}

fn delay_state_init(sample_rate: f64, max_delay_s: f64, interp: DelayInterp) -> DelayState, bool {
    guard dsp_is_finite(sample_rate) && dsp_is_finite(max_delay_s) && sample_rate > 0.0 && max_delay_s > 0.0 else {
        return DelayState { .. }, false;
    }
    let max_samps = max_delay_s * sample_rate;
    guard dsp_is_finite(max_samps) && max_samps <= DELAY_MAX_USABLE_SAMP else {
        return DelayState { .. }, false;
    }
    return DelayState {
        sample_rate:       sample_rate,
        max_delay_s:       max_delay_s,
        max_delay_samples: max_samps,
        write_pos:         0,
        interp:            interp,
        initialized:       true,
    }, true;
}

checkfree inline fn delay_read_cubic_causal(buf: const f32[:], wp: i64, int_d: i64, t: f32) -> f32 {
    guard buf.len == DELAY_LINE_CAP else { return 0.0; }
    if int_d == 0 {
        // Strictly causal 4-point backward Lagrange over x[n], x[n-1], x[n-2], x[n-3].
        let y0 = buf[wp % DELAY_LINE_CAP];
        let y1 = buf[(wp - 1) % DELAY_LINE_CAP];
        let y2 = buf[(wp - 2) % DELAY_LINE_CAP];
        let y3 = buf[(wp - 3) % DELAY_LINE_CAP];
        let tm1 = t - 1.0;
        let tm2 = t - 2.0;
        let tm3 = t - 3.0;
        let w0 = -tm1 * tm2 * tm3 * (1.0 / 6.0);
        let w1 = t * tm2 * tm3 * 0.5;
        let w2 = -t * tm1 * tm3 * 0.5;
        let w3 = t * tm1 * tm2 * (1.0 / 6.0);
        return w0 * y0 + w1 * y1 + w2 * y2 + w3 * y3;
    }
    // Centered 4-point Catmull-Rom Hermite around [n - int_d, n - int_d - 1].
    let p0 = buf[(wp - int_d + 1) % DELAY_LINE_CAP];
    let p1 = buf[(wp - int_d) % DELAY_LINE_CAP];
    let p2 = buf[(wp - int_d - 1) % DELAY_LINE_CAP];
    let p3 = buf[(wp - int_d - 2) % DELAY_LINE_CAP];
    let c0 = p1;
    let c1 = 0.5 * (p2 - p0);
    let c2 = p0 - 2.5 * p1 + 2.0 * p2 - 0.5 * p3;
    let c3 = 0.5 * (p3 - p0) + 1.5 * (p1 - p2);
    return ((c3 * t + c2) * t + c1) * t + c0;
}

checkfree inline fn delay_read_at(
    buf:           const f32[:],
    wp:            i64,
    delay_samples: f64,
    max_samples:   f64,
    interp:        DelayInterp,
) -> f32 {
    guard buf.len == DELAY_LINE_CAP else { return 0.0; }
    let max_cap: f64 = DELAY_MAX_USABLE_SAMP;
    let d = clamp(nodes_finite_f64(delay_samples, 0.0), 0.0, min(max_samples, max_cap));
    let int_d: i64 = clamp(d as! i64, 0, DELAY_MAX_USABLE_SAMP);
    let frac:  f32 = (d - int_d) as f32;
    if frac <= 0.0 {
        return buf[(wp - int_d) % DELAY_LINE_CAP];
    }
    if interp == DelayInterp.Cubic {
        return delay_read_cubic_causal(buf, wp, int_d, frac);
    }
    let y0 = buf[(wp - int_d) % DELAY_LINE_CAP];
    let y1 = buf[(wp - int_d - 1) % DELAY_LINE_CAP];
    return y0 + frac * (y1 - y0);
}

inline fn delay_seconds_to_samples(st: const DelayState&, delay_s: f64) -> f64 {
    let clean_s = clamp(nodes_finite_f64(delay_s, 0.0), 0.0, st.max_delay_s);
    return clamp(clean_s * st.sample_rate, 0.0, st.max_delay_samples);
}

// Initializes a mono fractional `DelayLine` for `sample_rate` and bounded `max_delay_s`.
//
// Example:
//   var dl = kometa_dsp::DelayLine { .. };
//   assert(dl.init(48000.0, 1.0, kometa_dsp::DelayInterp.Linear));
fn init(
    d:           DelayLine&,
    sample_rate: f64,
    max_delay_s: f64         = 1.0,
    interp:      DelayInterp = DelayInterp.Linear,
) -> bool {
    let st, ok = delay_state_init(sample_rate, max_delay_s, interp);
    d.state = st;
    d.reset();
    return ok;
}

// Initializes a stereo fractional `StereoDelayLine` for `sample_rate` and bounded `max_delay_s`.
fn init(
    d:           StereoDelayLine&,
    sample_rate: f64,
    max_delay_s: f64         = 1.0,
    interp:      DelayInterp = DelayInterp.Linear,
) -> bool {
    let st, ok = delay_state_init(sample_rate, max_delay_s, interp);
    d.state = st;
    d.reset();
    return ok;
}

// Clears all buffered samples and resets the write cursor to zero.
fn reset(d: DelayLine&) {
    d.state.write_pos = 0;
    for &x in d.buf {
        x = 0.0;
    }
}

// Clears both stereo delay buffers and resets the write cursor to zero.
fn reset(d: StereoDelayLine&) {
    d.state.write_pos = 0;
    for &x in d.buf_l {
        x = 0.0;
    }
    for &x in d.buf_r {
        x = 0.0;
    }
}

checkfree inline fn delay_step_one_channel(
    st:      DelayState&,
    buf:     f32[:],
    x:       f32,
    delay_s: f64,
    advance: bool,
) -> f32 {
    let clean_x = nodes_finite_f32(x);
    guard st.initialized && buf.len == DELAY_LINE_CAP else { return clean_x; }
    let wp = st.write_pos % DELAY_LINE_CAP;
    buf[wp] = clean_x;
    let d_samps = delay_seconds_to_samples(st, delay_s);
    let y = delay_read_at(buf, wp, d_samps, st.max_delay_samples, st.interp);
    if advance {
        st.write_pos = (wp + 1) % DELAY_LINE_CAP;
    }
    return nodes_finite_f32(y);
}

// Pushes one mono sample and returns the delayed sample at `delay_s` seconds.
checkfree fn process_sample(d: DelayLine&, x: f32, delay_s: f64) -> f32 {
    return delay_step_one_channel(d.state, d.buf[..], x, delay_s, true);
}

// Delays a mono buffer in place by `delay_s` seconds.
checkfree fn process_mono(d: DelayLine&, buf: f32[:], delay_s: f64) {
    guard d.state.initialized else { return; }
    let d_samps = delay_seconds_to_samples(d.state, delay_s);
    var wp = d.state.write_pos % DELAY_LINE_CAP;
    for i in 0..buf.len {
        let idx = wp % DELAY_LINE_CAP;
        d.buf[idx] = nodes_finite_f32(buf[i]);
        buf[i] = nodes_finite_f32(delay_read_at(d.buf[..], idx, d_samps, d.state.max_delay_samples, d.state.interp));
        wp = (idx + 1) % DELAY_LINE_CAP;
    }
    d.state.write_pos = wp;
}

// Delays a mono buffer in place with sample-accurate `delay_s_per_sample` automation.
checkfree fn process_mono_modulated(d: DelayLine&, buf: f32[:], delay_s_per_sample: const f32[:]) {
    let n = min(buf.len, delay_s_per_sample.len);
    guard d.state.initialized && n > 0 && n <= buf.len && n <= delay_s_per_sample.len else { return; }
    var wp = d.state.write_pos % DELAY_LINE_CAP;
    for i in 0..n {
        let idx = wp % DELAY_LINE_CAP;
        d.buf[idx] = nodes_finite_f32(buf[i]);
        let d_samps = delay_seconds_to_samples(d.state, delay_s_per_sample[i]);
        buf[i] = nodes_finite_f32(delay_read_at(d.buf[..], idx, d_samps, d.state.max_delay_samples, d.state.interp));
        wp = (idx + 1) % DELAY_LINE_CAP;
    }
    d.state.write_pos = wp;
}

// Pushes one stereo sample pair and returns the delayed `(left, right)` pair at `delay_s` seconds.
checkfree fn process_sample_stereo(d: StereoDelayLine&, l: f32, r: f32, delay_s: f64) -> f32, f32 {
    let clean_l = nodes_finite_f32(l);
    let clean_r = nodes_finite_f32(r);
    guard d.state.initialized else { return clean_l, clean_r; }
    let wp = d.state.write_pos % DELAY_LINE_CAP;
    d.buf_l[wp] = clean_l;
    d.buf_r[wp] = clean_r;
    let d_samps = delay_seconds_to_samples(d.state, delay_s);
    let out_l = delay_read_at(d.buf_l[..], wp, d_samps, d.state.max_delay_samples, d.state.interp);
    let out_r = delay_read_at(d.buf_r[..], wp, d_samps, d.state.max_delay_samples, d.state.interp);
    d.state.write_pos = (wp + 1) % DELAY_LINE_CAP;
    return nodes_finite_f32(out_l), nodes_finite_f32(out_r);
}

// Delays an interleaved stereo buffer in place by `delay_s` seconds.
checkfree fn process_stereo(d: StereoDelayLine&, interleaved: f32[:], delay_s: f64) {
    let frames = interleaved.len / 2;
    guard d.state.initialized && frames > 0 && frames * 2 <= interleaved.len else { return; }
    let d_samps = delay_seconds_to_samples(d.state, delay_s);
    var wp = d.state.write_pos % DELAY_LINE_CAP;
    for f in 0..frames {
        let idx = f * 2;
        let w = wp % DELAY_LINE_CAP;
        d.buf_l[w] = nodes_finite_f32(interleaved[idx]);
        d.buf_r[w] = nodes_finite_f32(interleaved[idx + 1]);
        interleaved[idx] = nodes_finite_f32(
            delay_read_at(d.buf_l[..], w, d_samps, d.state.max_delay_samples, d.state.interp),
        );
        interleaved[idx + 1] = nodes_finite_f32(
            delay_read_at(d.buf_r[..], w, d_samps, d.state.max_delay_samples, d.state.interp),
        );
        wp = (w + 1) % DELAY_LINE_CAP;
    }
    d.state.write_pos = wp;
}

// Delays planar stereo `left` and `right` buffers in place by `delay_s` seconds.
checkfree fn process_planar(d: StereoDelayLine&, left: f32[:], right: f32[:], delay_s: f64) {
    let frames = min(left.len, right.len);
    guard d.state.initialized && frames > 0 && frames <= left.len && frames <= right.len else { return; }
    let d_samps = delay_seconds_to_samples(d.state, delay_s);
    var wp = d.state.write_pos % DELAY_LINE_CAP;
    for f in 0..frames {
        let w = wp % DELAY_LINE_CAP;
        d.buf_l[w] = nodes_finite_f32(left[f]);
        d.buf_r[w] = nodes_finite_f32(right[f]);
        left[f] = nodes_finite_f32(
            delay_read_at(d.buf_l[..], w, d_samps, d.state.max_delay_samples, d.state.interp),
        );
        right[f] = nodes_finite_f32(
            delay_read_at(d.buf_r[..], w, d_samps, d.state.max_delay_samples, d.state.interp),
        );
        wp = (w + 1) % DELAY_LINE_CAP;
    }
    d.state.write_pos = wp;
}

// Delays planar stereo `left` and `right` buffers with per-sample `delay_s_per_sample`.
checkfree fn process_planar_modulated(
    d:                  StereoDelayLine&,
    left:               f32[:],
    right:              f32[:],
    delay_s_per_sample: const f32[:],
) {
    let frames = min(min(left.len, right.len), delay_s_per_sample.len);
    guard d.state.initialized && frames > 0
        && frames <= left.len && frames <= right.len && frames <= delay_s_per_sample.len
    else { return; }
    var wp = d.state.write_pos % DELAY_LINE_CAP;
    for f in 0..frames {
        let w = wp % DELAY_LINE_CAP;
        d.buf_l[w] = nodes_finite_f32(left[f]);
        d.buf_r[w] = nodes_finite_f32(right[f]);
        let d_samps = delay_seconds_to_samples(d.state, delay_s_per_sample[f]);
        left[f] = nodes_finite_f32(
            delay_read_at(d.buf_l[..], w, d_samps, d.state.max_delay_samples, d.state.interp),
        );
        right[f] = nodes_finite_f32(
            delay_read_at(d.buf_r[..], w, d_samps, d.state.max_delay_samples, d.state.interp),
        );
        wp = (w + 1) % DELAY_LINE_CAP;
    }
    d.state.write_pos = wp;
}

// ---- 3. StereoPannerNode (`StereoPanner`) -----------------------------------

// Equal-power stereo panner matching Web Audio `StereoPannerNode` for `pan` in `[-1.0, 1.0]`.
struct StereoPanner {
    pan:           f64 = 0.0,
    mono_gain_l:   f32 = 0.70710678,
    mono_gain_r:   f32 = 0.70710678,
    stereo_gain_l: f32 = 0.0,
    stereo_gain_r: f32 = 1.0,
}

// Updates `p.pan` (clamped to `[-1.0, 1.0]`, non-finite mapped to `0.0`) and caches equal-power gains.
fn set_pan(p: StereoPanner&, pan: f64) {
    let clean = clamp(nodes_finite_f64(pan, 0.0), -1.0, 1.0);
    p.pan = clean;
    if clean == 0.0 {
        let inv_s2 = DSP_INV_SQRT2 as f32;
        p.mono_gain_l = inv_s2;
        p.mono_gain_r = inv_s2;
        p.stereo_gain_l = 0.0;
        p.stereo_gain_r = 1.0;
        return;
    }
    if clean == -1.0 {
        p.mono_gain_l = 1.0;
        p.mono_gain_r = 0.0;
        p.stereo_gain_l = 1.0;
        p.stereo_gain_r = 0.0;
        return;
    }
    if clean == 1.0 {
        p.mono_gain_l = 0.0;
        p.mono_gain_r = 1.0;
        p.stereo_gain_l = 0.0;
        p.stereo_gain_r = 1.0;
        return;
    }
    let x_mono = (clean + 1.0) * 0.5;
    p.mono_gain_l = dsp_cos(x_mono * DSP_HALF_PI) as f32;
    p.mono_gain_r = dsp_sin(x_mono * DSP_HALF_PI) as f32;

    let x_stereo = if clean <= 0.0 { clean + 1.0 } else { clean };
    p.stereo_gain_l = dsp_cos(x_stereo * DSP_HALF_PI) as f32;
    p.stereo_gain_r = dsp_sin(x_stereo * DSP_HALF_PI) as f32;
}

// Creates a `StereoPanner` initialized at `pan` (`[-1.0, 1.0]`).
//
// Example:
//   var panner = kometa_dsp::stereopanner_init(-0.5);
fn stereopanner_init(pan: f64 = 0.0) -> StereoPanner {
    var p = StereoPanner { .. };
    p.set_pan(pan);
    return p;
}

inline fn pan_mono_pair(p: const StereoPanner&, x: f32) -> NodesStereoF32 {
    let clean = nodes_finite_f32(x);
    return NodesStereoF32 { l: clean * p.mono_gain_l, r: clean * p.mono_gain_r };
}

inline fn pan_stereo_pair(p: const StereoPanner&, l: f32, r: f32) -> NodesStereoF32 {
    let cl = nodes_finite_f32(l);
    let cr = nodes_finite_f32(r);
    if p.pan <= 0.0 {
        return NodesStereoF32 { l: cl + cr * p.stereo_gain_l, r: cr * p.stereo_gain_r };
    }
    return NodesStereoF32 { l: cl * p.stereo_gain_l, r: cr + cl * p.stereo_gain_r };
}

// Pans one mono sample into `(left, right)` using equal-power `cos/sin` weights.
fn pan_mono_sample(p: const StereoPanner&, x: f32) -> f32, f32 {
    let out = pan_mono_pair(p, x);
    return out.l, out.r;
}

// Pans one stereo `(left, right)` pair using the Web Audio stereo pan law.
fn pan_stereo_sample(p: const StereoPanner&, l: f32, r: f32) -> f32, f32 {
    let out = pan_stereo_pair(p, l, r);
    return out.l, out.r;
}

// Pans mono `mono_in` into planar `out_left` and `out_right`, returning frames written.
checkfree fn process_mono_to_stereo(
    p:         const StereoPanner&,
    mono_in:   const f32[:],
    out_left:  f32[:],
    out_right: f32[:],
) -> i64 {
    let n = min(mono_in.len, min(out_left.len, out_right.len));
    guard n > 0 && n <= mono_in.len && n <= out_left.len && n <= out_right.len else { return 0; }
    for i in 0..n {
        let out = pan_mono_pair(p, mono_in[i]);
        out_left[i] = out.l;
        out_right[i] = out.r;
    }
    return n;
}

// Pans an interleaved stereo buffer `(L, R, ...)` in place.
checkfree fn process_stereo(p: const StereoPanner&, interleaved: f32[:]) {
    let frames = interleaved.len / 2;
    guard frames > 0 && frames * 2 <= interleaved.len else { return; }
    for f in 0..frames {
        let idx = f * 2;
        let out = pan_stereo_pair(p, interleaved[idx], interleaved[idx + 1]);
        interleaved[idx] = out.l;
        interleaved[idx + 1] = out.r;
    }
}

// Pans planar stereo `left` and `right` buffers in place.
checkfree fn process_planar(p: const StereoPanner&, left: f32[:], right: f32[:]) {
    let frames = min(left.len, right.len);
    guard frames > 0 && frames <= left.len && frames <= right.len else { return; }
    for f in 0..frames {
        let out = pan_stereo_pair(p, left[f], right[f]);
        left[f] = out.l;
        right[f] = out.r;
    }
}

// Pans planar stereo `left` and `right` buffers with sample-accurate `pan_per_sample`.
fn process_planar_modulated(
    p:              StereoPanner&,
    left:           f32[:],
    right:          f32[:],
    pan_per_sample: const f32[:],
) {
    let frames = min(min(left.len, right.len), pan_per_sample.len);
    guard frames > 0 else { return; }
    for f in 0..frames {
        let target: f64 = pan_per_sample[f];
        if target != p.pan {
            p.set_pan(target);
        }
        let out = pan_stereo_pair(p, left[f], right[f]);
        left[f] = out.l;
        right[f] = out.r;
    }
}

// Pans `mono_in` into planar stereo outputs with sample-accurate `pan_per_sample`.
fn process_mono_to_stereo_modulated(
    p:              StereoPanner&,
    mono_in:        const f32[:],
    out_left:       f32[:],
    out_right:      f32[:],
    pan_per_sample: const f32[:],
) -> i64 {
    let frames = min(min(mono_in.len, pan_per_sample.len), min(out_left.len, out_right.len));
    guard frames > 0 else { return 0; }
    for f in 0..frames {
        let target: f64 = pan_per_sample[f];
        if target != p.pan {
            p.set_pan(target);
        }
        let out = pan_mono_pair(p, mono_in[f]);
        out_left[f] = out.l;
        out_right[f] = out.r;
    }
    return frames;
}

// ---- 4. WaveShaperNode (`WaveShaper`) ---------------------------------------

// Oversampling factor applied around the nonlinear shaping curve.
enum WaveShaperOversample {
    None,
    X2,
    X4,
}

// Persistent anti-aliasing 4th-order Butterworth up/down filter bank for `WaveShaper`.
struct WaveShaperFilter {
    c1:    BiquadCoeffs = BiquadCoeffs { .. },
    c2:    BiquadCoeffs = BiquadCoeffs { .. },
    up_l1: BiquadState  = BiquadState { .. },
    up_l2: BiquadState  = BiquadState { .. },
    dn_l1: BiquadState  = BiquadState { .. },
    dn_l2: BiquadState  = BiquadState { .. },
    up_r1: BiquadState  = BiquadState { .. },
    up_r2: BiquadState  = BiquadState { .. },
    dn_r1: BiquadState  = BiquadState { .. },
    dn_r2: BiquadState  = BiquadState { .. },
}

// Nonlinear transfer-curve waveshaper matching Web Audio `WaveShaperNode` (`None`, `2x`, `4x`).
struct WaveShaper {
    curve:      f32[4096]            = [0.0; 4096],
    curve_len:  i64                  = 0,
    has_curve:  bool                 = false,
    oversample: WaveShaperOversample = WaveShaperOversample.None,
    filter:     WaveShaperFilter     = WaveShaperFilter { .. },
}

struct WsCurveInfo {
    nm1:      f64 = 0.0,
    half_nm1: f64 = 0.0,
    y_lo:     f64 = 0.0,
    y_hi:     f64 = 0.0,
}

checkfree inline fn ws_curve_info(curve: const f32[:]) -> WsCurveInfo {
    let n = curve.len;
    guard n >= 2 else { return WsCurveInfo { .. }; }
    let nm1: f64 = n - 1;
    return WsCurveInfo {
        nm1:      nm1,
        half_nm1: nm1 * 0.5,
        y_lo:     nodes_finite_f32(curve[0]),
        y_hi:     nodes_finite_f32(curve[n - 1]),
    };
}

checkfree inline fn waveshaper_eval_fast(curve: const f32[:], meta: const WsCurveInfo&, x: f64) -> f64 {
    let n = curve.len;
    let v = meta.half_nm1 * (x + 1.0);
    if v <= 0.0 { return meta.y_lo; }
    if v >= meta.nm1 { return meta.y_hi; }
    var idx: i64 = v as! i64;
    if idx < 0 { idx = 0; }
    if idx > n - 2 { idx = n - 2; }
    guard idx >= 0 && idx + 1 < n else { return meta.y_hi; }
    let frac = v - idx;
    let y0: f64 = nodes_finite_f32(curve[idx]);
    let y1: f64 = nodes_finite_f32(curve[idx + 1]);
    return (1.0 - frac) * y0 + frac * y1;
}

inline fn waveshaper_biquad_f64(c: const BiquadCoeffs&, st: BiquadState&, xf: f64) -> f64 {
    let y = c.b0 * xf + st.z1;
    var z1 = c.b1 * xf - c.a1 * y + st.z2;
    var z2 = c.b2 * xf - c.a2 * y;
    if !dsp_is_finite(y) || !dsp_is_finite(z1) || !dsp_is_finite(z2) {
        st.z1 = 0.0;
        st.z2 = 0.0;
        return 0.0;
    }
    if z1 > -BIQUAD_DENORMAL_EPS && z1 < BIQUAD_DENORMAL_EPS { z1 = 0.0; }
    if z2 > -BIQUAD_DENORMAL_EPS && z2 < BIQUAD_DENORMAL_EPS { z2 = 0.0; }
    st.z1 = z1;
    st.z2 = z2;
    return y;
}

// Initializes anti-aliasing Butterworth filter coefficients for `oversample`.
fn waveshaper_filter_init(oversample: WaveShaperOversample) -> WaveShaperFilter {
    var flt = WaveShaperFilter { .. };
    match oversample {
        None => {},
        X2 => {
            let c1, _ = biquad_design(BiquadKind.Lowpass, 1.0, WS_NORM_FC_X2, WS_BUTTER_Q1);
            let c2, _ = biquad_design(BiquadKind.Lowpass, 1.0, WS_NORM_FC_X2, WS_BUTTER_Q2);
            flt.c1 = c1;
            flt.c2 = c2;
        },
        X4 => {
            let c1, _ = biquad_design(BiquadKind.Lowpass, 1.0, WS_NORM_FC_X4, WS_BUTTER_Q1);
            let c2, _ = biquad_design(BiquadKind.Lowpass, 1.0, WS_NORM_FC_X4, WS_BUTTER_Q2);
            flt.c1 = c1;
            flt.c2 = c2;
        },
    }
    return flt;
}

// Clears all oversampling lowpass filter states back to zero.
fn reset(flt: WaveShaperFilter&) {
    flt.up_l1.reset();
    flt.up_l2.reset();
    flt.dn_l1.reset();
    flt.dn_l2.reset();
    flt.up_r1.reset();
    flt.up_r2.reset();
    flt.dn_r1.reset();
    flt.dn_r2.reset();
}

// Creates a `WaveShaper` with optional `oversample` mode (`None`, `X2`, or `X4`).
//
// Example:
//   var ws = kometa_dsp::waveshaper_init(kometa_dsp::WaveShaperOversample.X2);
fn waveshaper_init(oversample: WaveShaperOversample = WaveShaperOversample.None) -> WaveShaper {
    return WaveShaper {
        curve:      [0.0; 4096],
        curve_len:  0,
        has_curve:  false,
        oversample: oversample,
        filter:     waveshaper_filter_init(oversample),
    };
}

// Updates oversampling mode and reinitializes anti-aliasing filter states when changed.
fn set_oversample(ws: WaveShaper&, oversample: WaveShaperOversample) {
    if ws.oversample == oversample {
        return;
    }
    ws.oversample = oversample;
    ws.filter = waveshaper_filter_init(oversample);
}

// Installs a transfer curve (`len` in `[2, 4096]`), sanitizing non-finite curve entries to `0.0`.
fn set_curve(ws: WaveShaper&, curve: const f32[:]) -> bool {
    guard curve.len >= 2 && curve.len <= WS_MAX_CURVE_LEN else {
        return false;
    }
    for i in 0..curve.len {
        ws.curve[i] = nodes_finite_f32(curve[i]);
    }
    ws.curve_len = curve.len;
    ws.has_curve = true;
    return true;
}

// Removes any installed curve so the `WaveShaper` acts as a unity passthrough.
fn clear_curve(ws: WaveShaper&) {
    ws.has_curve = false;
    ws.curve_len = 0;
}

// Clears oversampling filter states while preserving the installed curve.
fn reset(ws: WaveShaper&) {
    ws.filter.reset();
}

// Evaluates linear-interpolated Web Audio waveshaper mapping of `x` across `curve` (`len >= 2`).
// Returns sanitized `x` unmodified when `curve.len < 2`.
checkfree inline fn waveshaper_eval_curve(curve: const f32[:], x: f32) -> f32 {
    let clean = nodes_finite_f32(x);
    guard curve.len >= 2 else { return clean; }
    let meta = ws_curve_info(curve);
    return waveshaper_eval_fast(curve, meta, clean) as f32;
}

checkfree inline fn waveshaper_step_oversampled(
    c1:     const BiquadCoeffs&,
    c2:     const BiquadCoeffs&,
    up1:    BiquadState&,
    up2:    BiquadState&,
    dn1:    BiquadState&,
    dn2:    BiquadState&,
    curve:  const f32[:],
    meta:   const WsCurveInfo&,
    x:      f32,
    factor: i64,
) -> f32 {
    let clean:      f64 = nodes_finite_f32(x);
    let factor_f64: f64 = factor;
    var out: f64 = 0.0;
    for k in 0..factor {
        let u1 = waveshaper_biquad_f64(c1, up1, if k == 0 { clean * factor_f64 } else { 0.0 });
        let u2 = waveshaper_biquad_f64(c2, up2, u1);
        let sh = waveshaper_eval_fast(curve, meta, u2);
        let d1 = waveshaper_biquad_f64(c1, dn1, sh);
        out = waveshaper_biquad_f64(c2, dn2, d1);
    }
    return nodes_finite_f32(out as f32);
}

// Processes a mono buffer through an arbitrary external `curve` slice using `oversample`.
checkfree fn waveshaper_process_curve_mono(
    flt:        WaveShaperFilter&,
    oversample: WaveShaperOversample,
    curve:      const f32[:],
    buf:        f32[:],
) {
    guard curve.len >= 2 else {
        for &s in buf { s = nodes_finite_f32(s); }
        return;
    }
    let meta = ws_curve_info(curve);
    if oversample == WaveShaperOversample.None {
        for &s in buf { s = waveshaper_eval_fast(curve, meta, nodes_finite_f32(s)) as f32; }
        return;
    }
    let factor: i64 = if oversample == WaveShaperOversample.X4 { 4 } else { 2 };
    for &s in buf {
        s = waveshaper_step_oversampled(flt.c1, flt.c2, flt.up_l1, flt.up_l2, flt.dn_l1, flt.dn_l2, curve, meta, s, factor);
    }
}

// Processes planar stereo buffers through an arbitrary external `curve` slice using `oversample`.
checkfree fn waveshaper_process_curve_planar(
    flt:        WaveShaperFilter&,
    oversample: WaveShaperOversample,
    curve:      const f32[:],
    left:       f32[:],
    right:      f32[:],
) {
    let frames = min(left.len, right.len);
    guard frames > 0 && frames <= left.len && frames <= right.len else { return; }
    guard curve.len >= 2 else {
        for i in 0..frames {
            left[i] = nodes_finite_f32(left[i]);
            right[i] = nodes_finite_f32(right[i]);
        }
        return;
    }
    let meta = ws_curve_info(curve);
    if oversample == WaveShaperOversample.None {
        for i in 0..frames {
            left[i] = waveshaper_eval_fast(curve, meta, nodes_finite_f32(left[i])) as f32;
            right[i] = waveshaper_eval_fast(curve, meta, nodes_finite_f32(right[i])) as f32;
        }
        return;
    }
    let factor: i64 = if oversample == WaveShaperOversample.X4 { 4 } else { 2 };
    for i in 0..frames {
        left[i] = waveshaper_step_oversampled(
            flt.c1, flt.c2, flt.up_l1, flt.up_l2, flt.dn_l1, flt.dn_l2, curve, meta, left[i], factor,
        );
        right[i] = waveshaper_step_oversampled(
            flt.c1, flt.c2, flt.up_r1, flt.up_r2, flt.dn_r1, flt.dn_r2, curve, meta, right[i], factor,
        );
    }
}

// Processes an interleaved stereo buffer through an external `curve` slice using `oversample`.
checkfree fn waveshaper_process_curve_stereo(
    flt:         WaveShaperFilter&,
    oversample:  WaveShaperOversample,
    curve:       const f32[:],
    interleaved: f32[:],
) {
    let frames = interleaved.len / 2;
    guard frames > 0 && frames * 2 <= interleaved.len else { return; }
    guard curve.len >= 2 else {
        for i in 0..(frames * 2) { interleaved[i] = nodes_finite_f32(interleaved[i]); }
        return;
    }
    let meta = ws_curve_info(curve);
    if oversample == WaveShaperOversample.None {
        for f in 0..frames {
            let idx = f * 2;
            interleaved[idx] = waveshaper_eval_fast(curve, meta, nodes_finite_f32(interleaved[idx])) as f32;
            interleaved[idx + 1] = waveshaper_eval_fast(curve, meta, nodes_finite_f32(interleaved[idx + 1])) as f32;
        }
        return;
    }
    let factor: i64 = if oversample == WaveShaperOversample.X4 { 4 } else { 2 };
    for f in 0..frames {
        let idx = f * 2;
        interleaved[idx] = waveshaper_step_oversampled(
            flt.c1, flt.c2, flt.up_l1, flt.up_l2, flt.dn_l1, flt.dn_l2, curve, meta, interleaved[idx], factor,
        );
        interleaved[idx + 1] = waveshaper_step_oversampled(
            flt.c1, flt.c2, flt.up_r1, flt.up_r2, flt.dn_r1, flt.dn_r2, curve, meta, interleaved[idx + 1], factor,
        );
    }
}

checkfree inline fn waveshaper_active_curve(ws: const WaveShaper&) -> const f32[:] {
    let n = ws.curve_len;
    guard ws.has_curve && n >= 2 && n <= ws.curve.len else {
        return ws.curve[0..0];
    }
    return ws.curve[0..n];
}

// Processes a mono `f32` buffer in place through `ws`.
checkfree fn process_mono(ws: WaveShaper&, buf: f32[:]) {
    let curve = waveshaper_active_curve(ws);
    waveshaper_process_curve_mono(ws.filter, ws.oversample, curve, buf);
}

// Processes planar stereo `left` and `right` buffers in place through `ws`.
checkfree fn process_planar(ws: WaveShaper&, left: f32[:], right: f32[:]) {
    let curve = waveshaper_active_curve(ws);
    waveshaper_process_curve_planar(ws.filter, ws.oversample, curve, left, right);
}

// Processes an interleaved stereo buffer in place through `ws`.
checkfree fn process_stereo(ws: WaveShaper&, interleaved: f32[:]) {
    let curve = waveshaper_active_curve(ws);
    waveshaper_process_curve_stereo(ws.filter, ws.oversample, curve, interleaved);
}

// ---- 5. IIRFilterNode (`IirCoeffs`, `IirState`, `IirFilter`) ----------------

// Normalized Direct Form II Transposed IIR coefficients (`a[0] = 1.0`) up to order 20.
struct IirCoeffs {
    b:           f64[21] = [0.0; 21],
    a:           f64[21] = [0.0; 21],
    tap_count:   i64     = 1,
    order:       i64     = 0,
    initialized: bool    = false,
}

// Per-channel Direct Form II Transposed delay registers for `IirCoeffs`.
struct IirState {
    z: f64[20] = [0.0; 20],
}

// Stereo convenience wrapper combining normalized `IirCoeffs` with left and right `IirState`.
struct IirFilter {
    coeffs: IirCoeffs = IirCoeffs { .. },
    left:   IirState  = IirState { .. },
    right:  IirState  = IirState { .. },
}

// Designs normalized `IirCoeffs` from `feedforward` (`b`) and `feedback` (`a`) taps (1..21 taps).
// Validates finite values, non-zero `a[0]`, and at least one non-zero `feedforward` tap.
//
// Example:
//   let ff: f64[2] = [0.5, 0.5];
//   let fb: f64[1] = [1.0];
//   let c, ok = kometa_dsp::iir_design(ff, fb);
//   assert(ok);
fn iir_design(feedforward: const f64[:], feedback: const f64[:]) -> IirCoeffs, bool {
    guard feedforward.len >= 1 && feedforward.len <= IIR_MAX_COEFFS else {
        return IirCoeffs { .. }, false;
    }
    guard feedback.len >= 1 && feedback.len <= IIR_MAX_COEFFS else {
        return IirCoeffs { .. }, false;
    }
    var has_nonzero_b = false;
    for x in feedforward {
        guard dsp_is_finite(x) else { return IirCoeffs { .. }, false; }
        if x != 0.0 { has_nonzero_b = true; }
    }
    guard has_nonzero_b else { return IirCoeffs { .. }, false; }
    for x in feedback {
        guard dsp_is_finite(x) else { return IirCoeffs { .. }, false; }
    }

    let a0 = feedback[0];
    let abs_a0 = if a0 < 0.0 { -a0 } else { a0 };
    guard abs_a0 > IIR_MIN_A0_EPS else { return IirCoeffs { .. }, false; }
    let inv_a0 = 1.0 / a0;

    let taps = max(feedforward.len, feedback.len);
    var out = IirCoeffs {
        b:           [0.0; 21],
        a:           [0.0; 21],
        tap_count:   taps,
        order:       taps - 1,
        initialized: true,
    };
    for i in 0..taps {
        let bv = if i < feedforward.len { feedforward[i] * inv_a0 } else { 0.0 };
        let av = if i < feedback.len { feedback[i] * inv_a0 } else { 0.0 };
        guard dsp_is_finite(bv) && dsp_is_finite(av) else {
            return IirCoeffs { .. }, false;
        }
        out.b[i] = bv;
        out.a[i] = av;
    }
    out.a[0] = 1.0;
    return out, true;
}

// Designs normalized `IirCoeffs` from `f32` coefficient slices.
fn iir_design_f32(feedforward: const f32[:], feedback: const f32[:]) -> IirCoeffs, bool {
    guard feedforward.len >= 1 && feedforward.len <= IIR_MAX_COEFFS else {
        return IirCoeffs { .. }, false;
    }
    guard feedback.len >= 1 && feedback.len <= IIR_MAX_COEFFS else {
        return IirCoeffs { .. }, false;
    }
    var ff64: f64[21] = [0.0; 21];
    var fb64: f64[21] = [0.0; 21];
    for i in 0..feedforward.len { ff64[i] = feedforward[i]; }
    for i in 0..feedback.len { fb64[i] = feedback[i]; }
    return iir_design(ff64[0..feedforward.len], fb64[0..feedback.len]);
}

// Initializes an `IirFilter` from `f64` feedforward and feedback coefficient slices.
fn iir_init(feedforward: const f64[:], feedback: const f64[:]) -> IirFilter, bool {
    let coeffs, ok = iir_design(feedforward, feedback);
    guard ok else { return IirFilter { .. }, false; }
    return IirFilter { coeffs: coeffs, left: IirState { .. }, right: IirState { .. } }, true;
}

// Initializes an `IirFilter` from `f32` feedforward and feedback coefficient slices.
fn iir_init_f32(feedforward: const f32[:], feedback: const f32[:]) -> IirFilter, bool {
    let coeffs, ok = iir_design_f32(feedforward, feedback);
    guard ok else { return IirFilter { .. }, false; }
    return IirFilter { coeffs: coeffs, left: IirState { .. }, right: IirState { .. } }, true;
}

// Clears delay registers of a single `IirState`.
checkfree fn reset(st: IirState&) {
    for &z in st.z {
        z = 0.0;
    }
}

// Clears both left and right delay registers of an `IirFilter`.
fn reset(f: IirFilter&) {
    f.left.reset();
    f.right.reset();
}

// Processes one `f32` sample through Direct Form II Transposed `IirCoeffs` in `f64` precision.
// Flushes denormals below `1e-24` and zeroes state if any register becomes non-finite.
checkfree fn process_sample(c: const IirCoeffs&, st: IirState&, x: f32) -> f32 {
    let xf: f64 = nodes_finite_f32(x);
    guard c.initialized && c.tap_count >= 1 && c.tap_count <= IIR_MAX_COEFFS else {
        return xf as f32;
    }
    let order = c.order;
    guard order >= 0 && order <= IIR_MAX_ORDER else {
        return xf as f32;
    }
    if order == 0 {
        let y0 = c.b[0] * xf;
        return if dsp_is_finite(y0) { nodes_finite_f32(y0 as f32) } else { 0.0 };
    }

    let y = c.b[0] * xf + st.z[0];
    if !dsp_is_finite(y) {
        st.reset();
        return 0.0;
    }
    for j in 0..(order - 1) {
        var nj = c.b[j + 1] * xf - c.a[j + 1] * y + st.z[j + 1];
        if !dsp_is_finite(nj) {
            st.reset();
            return 0.0;
        }
        if nj > -IIR_DENORMAL_EPS && nj < IIR_DENORMAL_EPS {
            nj = 0.0;
        }
        st.z[j] = nj;
    }
    var nlast = c.b[order] * xf - c.a[order] * y;
    if !dsp_is_finite(nlast) {
        st.reset();
        return 0.0;
    }
    if nlast > -IIR_DENORMAL_EPS && nlast < IIR_DENORMAL_EPS {
        nlast = 0.0;
    }
    st.z[order - 1] = nlast;
    return nodes_finite_f32(y as f32);
}

// Processes a mono `f32` buffer through `c` and `st` in place.
checkfree fn process_mono(c: const IirCoeffs&, st: IirState&, buf: f32[:]) {
    for &s in buf {
        s = c.process_sample(st, s);
    }
}

// Processes a mono `f32` buffer through `f.coeffs` and `f.left` in place.
checkfree fn process_mono(f: IirFilter&, buf: f32[:]) {
    f.coeffs.process_mono(f.left, buf);
}

// Processes planar stereo `left` and `right` buffers in place.
checkfree fn process_planar(f: IirFilter&, left: f32[:], right: f32[:]) {
    let frames = min(left.len, right.len);
    guard frames > 0 && frames <= left.len && frames <= right.len else { return; }
    for i in 0..frames {
        left[i] = f.coeffs.process_sample(f.left, left[i]);
        right[i] = f.coeffs.process_sample(f.right, right[i]);
    }
}

// Processes an interleaved stereo buffer in place, leaving any trailing unpaired sample untouched.
checkfree fn process_stereo(f: IirFilter&, interleaved: f32[:]) {
    let frames = interleaved.len / 2;
    guard frames > 0 && frames * 2 <= interleaved.len else { return; }
    for i in 0..frames {
        let idx = i * 2;
        interleaved[idx] = f.coeffs.process_sample(f.left, interleaved[idx]);
        interleaved[idx + 1] = f.coeffs.process_sample(f.right, interleaved[idx + 1]);
    }
}

struct NodesComplex {
    re: f64 = 0.0,
    im: f64 = 0.0,
}

checkfree inline fn iir_eval_poly_zinv(poly: const f64[:], taps: i64, cos_w: f64, sin_neg_w: f64) -> NodesComplex {
    guard taps >= 1 && taps <= poly.len else { return NodesComplex { .. }; }
    var k = taps - 1;
    var re = poly[k];
    var im = 0.0;
    while k > 0 {
        k -= 1;
        let next_re = poly[k] + re * cos_w - im * sin_neg_w;
        let next_im = re * sin_neg_w + im * cos_w;
        re = next_re;
        im = next_im;
    }
    return NodesComplex { re: re, im: im };
}

// Evaluates the complex frequency response `H(e^(j*w))` at `freq_hz`, returning
// `(linear_magnitude, phase_radians)` with `phase_radians` in `[-PI, PI]`.
fn frequency_response(c: const IirCoeffs&, sample_rate: f64, freq_hz: f64) -> f64, f64 {
    guard c.initialized && c.tap_count >= 1 && c.tap_count <= IIR_MAX_COEFFS else {
        return 0.0, 0.0;
    }
    guard dsp_is_finite(sample_rate) && dsp_is_finite(freq_hz) && sample_rate > 0.0
        && freq_hz >= 0.0 && freq_hz <= 0.5 * sample_rate
    else {
        return 0.0, 0.0;
    }
    let w = DSP_TAU * freq_hz / sample_rate;
    let cos_w = dsp_cos(w);
    let sin_neg_w = -dsp_sin(w);
    let num = iir_eval_poly_zinv(c.b[..], c.tap_count, cos_w, sin_neg_w);
    let den = iir_eval_poly_zinv(c.a[..], c.tap_count, cos_w, sin_neg_w);

    let num2 = num.re * num.re + num.im * num.im;
    let den2 = den.re * den.re + den.im * den.im;
    guard dsp_is_finite(num2) && dsp_is_finite(den2) else { return 0.0, 0.0; }
    guard den2 > IIR_MIN_DEN2_EPS else { return dsp_db_to_lin(IIR_MAX_GAIN_DB), 0.0; }

    let mag = if num2 > 0.0 { dsp_sqrt(num2 / den2) } else { 0.0 };
    guard mag > 0.0 else { return 0.0, 0.0; }

    let h_re = num.re * den.re + num.im * den.im;
    let h_im = num.im * den.re - num.re * den.im;
    return mag, biquad_atan2(h_im, h_re);
}

// Evaluates `IirFilter` complex frequency response `(linear_magnitude, phase_radians)` at `freq_hz`.
fn frequency_response(f: const IirFilter&, sample_rate: f64, freq_hz: f64) -> f64, f64 {
    return f.coeffs.frequency_response(sample_rate, freq_hz);
}

// Evaluates `IirCoeffs.frequency_response` across `freqs` into `out_mag` and `out_phase`.
// Writes `NaN` for frequencies outside `[0, 0.5 * sample_rate]`, matching `IIRFilterNode.getFrequencyResponse`.
checkfree fn frequency_response_batch(
    c:           const IirCoeffs&,
    sample_rate: f64,
    freqs:       const f32[:],
    out_mag:     f32[:],
    out_phase:   f32[:],
) -> bool {
    let n = min(freqs.len, min(out_mag.len, out_phase.len));
    guard n > 0 && n <= freqs.len && n <= out_mag.len && n <= out_phase.len
        && dsp_is_finite(sample_rate) && sample_rate > 0.0
    else {
        return false;
    }
    let qnan = nodes_qnan_f32();
    let nyq = 0.5 * sample_rate;
    for i in 0..n {
        let fh: f64 = freqs[i];
        if c.initialized && dsp_is_finite(fh) && fh >= 0.0 && fh <= nyq {
            let mg, ph = c.frequency_response(sample_rate, fh);
            out_mag[i] = mg as f32;
            out_phase[i] = ph as f32;
        } else {
            out_mag[i] = qnan;
            out_phase[i] = qnan;
        }
    }
    return c.initialized;
}

// Evaluates `IirFilter.frequency_response` in batch matching Web Audio `IIRFilterNode.getFrequencyResponse`.
inline fn frequency_response_batch(
    f:           const IirFilter&,
    sample_rate: f64,
    freqs:       const f32[:],
    out_mag:     f32[:],
    out_phase:   f32[:],
) -> bool {
    return f.coeffs.frequency_response_batch(sample_rate, freqs, out_mag, out_phase);
}

// ---- 6. AudioParam Sample-Accurate Stepper (`AudioParamStepper`) ------------

// Web Audio `AudioParam` scheduled automation event kinds.
enum AudioParamEventKind {
    SetValue,
    LinearRamp,
    ExponentialRamp,
    SetTarget,
    ValueCurve,
}

// Single scheduled `AudioParam` automation event stored inline inside `AudioParamStepper`.
struct AudioParamEvent {
    kind:         AudioParamEventKind = AudioParamEventKind.SetValue,
    time_s:       f64                 = 0.0,
    value:        f64                 = 0.0,
    time_const_s: f64                 = 0.0,
    anchor_time:  f64                 = 0.0,
    anchor_value: f64                 = 0.0,
    curve_offset: i64                 = 0,
    curve_len:    i64                 = 0,
}

// Sample-accurate Web Audio `AudioParam` timeline evaluator across 128-frame render blocks.
// Zero heap allocations and zero `libm` calls (exponential curves via `dsp_exp2`/`dsp_log2`).
struct AudioParamStepper {
    value:         f64                 = 0.0,
    base_value:    f64                 = 0.0,
    default_value: f64                 = 0.0,
    min_value:     f64                 = -3.4e38,
    max_value:     f64                 = 3.4e38,
    sample_rate:   f64                 = 48000.0,
    current_frame: i64                 = 0,
    event_count:   i64                 = 0,
    curve_used:    i64                 = 0,
    events:        AudioParamEvent[64] = [AudioParamEvent { .. }; 64],
    curve_pool:    f32[2048]           = [0.0; 2048],
}

inline fn audioparam_clamp(p: const AudioParamStepper&, v: f64) -> f64 {
    let clean = nodes_finite_f64(v, p.default_value);
    return clamp(clean, p.min_value, p.max_value);
}

// Initializes an existing `AudioParamStepper` in place without allocating a temporary copy.
fn init(
    p:             AudioParamStepper&,
    default_value: f64,
    min_value:     f64 = -3.4e38,
    max_value:     f64 = 3.4e38,
    sample_rate:   f64 = 48000.0,
) -> bool {
    let ok = dsp_is_finite(default_value)
        && dsp_is_finite(min_value)
        && dsp_is_finite(max_value)
        && dsp_is_finite(sample_rate)
        && min_value <= max_value
        && sample_rate > 0.0;
    guard ok else {
        return false;
    }
    let dv = clamp(default_value, min_value, max_value);
    p.value = dv;
    p.base_value = dv;
    p.default_value = dv;
    p.min_value = min_value;
    p.max_value = max_value;
    p.sample_rate = sample_rate;
    p.current_frame = 0;
    p.event_count = 0;
    p.curve_used = 0;
    return true;
}

// Initializes an `AudioParamStepper` for `sample_rate` and value range `[min_value, max_value]`.
//
// Example:
//   var ap, ok = kometa_dsp::audioparam_init(1.0, 0.0, 2.0, 48000.0);
//   assert(ok);
fn audioparam_init(
    default_value: f64,
    min_value:     f64 = -3.4e38,
    max_value:     f64 = 3.4e38,
    sample_rate:   f64 = 48000.0,
) -> AudioParamStepper, bool {
    var out = AudioParamStepper { .. };
    let ok = out.init(default_value, min_value, max_value, sample_rate);
    return out, ok;
}

// Clears all scheduled events, resets `current_frame = 0`, and sets intrinsic value to `value`.
fn reset(p: AudioParamStepper&, value: f64) {
    let v = audioparam_clamp(p, value);
    p.value = v;
    p.base_value = v;
    p.current_frame = 0;
    p.event_count = 0;
    p.curve_used = 0;
}

// Updates the intrinsic baseline parameter value immediately without clearing events.
fn set_value(p: AudioParamStepper&, value: f64) {
    let v = audioparam_clamp(p, value);
    p.base_value = v;
    p.value = v;
}

fn audioparam_insert_event(p: AudioParamStepper&, ev: AudioParamEvent) -> bool {
    guard p.event_count >= 0 && p.event_count < AUDIO_PARAM_MAX_EVENTS else {
        return false;
    }
    var pos = p.event_count;
    while pos > 0 && p.events[pos - 1].time_s > ev.time_s {
        p.events[pos] = p.events[pos - 1];
        pos -= 1;
    }
    p.events[pos] = ev;
    p.event_count += 1;
    return true;
}

// Schedules an immediate value change at `start_time_s`.
fn set_value_at_time(p: AudioParamStepper&, value: f64, start_time_s: f64) -> bool {
    guard dsp_is_finite(value) && dsp_is_finite(start_time_s) && start_time_s >= 0.0 else {
        return false;
    }
    return audioparam_insert_event(
        p,
        AudioParamEvent {
            kind:   AudioParamEventKind.SetValue,
            time_s: start_time_s,
            value:  value,
            ..
        },
    );
}

// Schedules a linear ramp ending at `(end_time_s, value)`.
fn linear_ramp_to_value_at_time(p: AudioParamStepper&, value: f64, end_time_s: f64) -> bool {
    guard dsp_is_finite(value) && dsp_is_finite(end_time_s) && end_time_s >= 0.0 else {
        return false;
    }
    let anchor_t = if p.sample_rate > 0.0 { p.current_frame / p.sample_rate } else { 0.0 };
    return audioparam_insert_event(
        p,
        AudioParamEvent {
            kind:         AudioParamEventKind.LinearRamp,
            time_s:       end_time_s,
            value:        value,
            anchor_time:  anchor_t,
            anchor_value: p.value,
            ..
        },
    );
}

// Schedules an exponential ramp ending at `(end_time_s, value)`. Rejects `value == 0.0`.
fn exponential_ramp_to_value_at_time(p: AudioParamStepper&, value: f64, end_time_s: f64) -> bool {
    guard dsp_is_finite(value) && value != 0.0 && dsp_is_finite(end_time_s) && end_time_s >= 0.0 else {
        return false;
    }
    let anchor_t = if p.sample_rate > 0.0 { p.current_frame / p.sample_rate } else { 0.0 };
    return audioparam_insert_event(
        p,
        AudioParamEvent {
            kind:         AudioParamEventKind.ExponentialRamp,
            time_s:       end_time_s,
            value:        value,
            anchor_time:  anchor_t,
            anchor_value: p.value,
            ..
        },
    );
}

// Schedules an exponential approach to `target` beginning at `start_time_s` with `time_constant_s`.
fn set_target_at_time(p: AudioParamStepper&, target: f64, start_time_s: f64, time_constant_s: f64) -> bool {
    guard dsp_is_finite(target) && dsp_is_finite(start_time_s) && dsp_is_finite(time_constant_s)
        && start_time_s >= 0.0 && time_constant_s >= 0.0
    else {
        return false;
    }
    return audioparam_insert_event(
        p,
        AudioParamEvent {
            kind:         AudioParamEventKind.SetTarget,
            time_s:       start_time_s,
            value:        target,
            time_const_s: time_constant_s,
            ..
        },
    );
}

// Schedules a piecewise-linear `values` curve over `[start_time_s, start_time_s + duration_s]`.
fn set_value_curve_at_time(
    p:            AudioParamStepper&,
    values:       const f32[:],
    start_time_s: f64,
    duration_s:   f64,
) -> bool {
    guard values.len >= 2 && dsp_is_finite(start_time_s) && dsp_is_finite(duration_s)
        && start_time_s >= 0.0 && duration_s > 0.0
    else {
        return false;
    }
    guard p.event_count < AUDIO_PARAM_MAX_EVENTS
        && p.curve_used >= 0
        && p.curve_used + values.len <= AUDIO_PARAM_MAX_CURVE_POINTS
    else {
        return false;
    }
    for v in values {
        guard dsp_is_finite_f32(v) else { return false; }
    }
    let off = p.curve_used;
    for i in 0..values.len {
        p.curve_pool[off + i] = values[i];
    }
    let ev = AudioParamEvent {
        kind:         AudioParamEventKind.ValueCurve,
        time_s:       start_time_s,
        value:        values[values.len - 1],
        time_const_s: duration_s,
        curve_offset: off,
        curve_len:    values.len,
        ..
    };
    guard audioparam_insert_event(p, ev) else {
        return false;
    }
    p.curve_used = off + values.len;
    return true;
}

fn audioparam_compact_curves(p: AudioParamStepper&) {
    var next_off:   i64 = 0;
    var min_search: i64 = 0;
    let count = clamp(p.event_count, 0, AUDIO_PARAM_MAX_EVENTS);
    for _ in 0..count {
        var best_idx: i64 = -1;
        var best_off: i64 = AUDIO_PARAM_MAX_CURVE_POINTS + 1;
        for i in 0..count {
            if p.events[i].kind != AudioParamEventKind.ValueCurve {
                continue;
            }
            let off = p.events[i].curve_offset;
            if off >= min_search && off < best_off {
                best_off = off;
                best_idx = i;
            }
        }
        if best_idx < 0 {
            break;
        }
        let clen = p.events[best_idx].curve_len;
        if clen > 0 && best_off + clen <= AUDIO_PARAM_MAX_CURVE_POINTS {
            if best_off != next_off {
                for k in 0..clen {
                    p.curve_pool[next_off + k] = p.curve_pool[best_off + k];
                }
                p.events[best_idx].curve_offset = next_off;
            }
            next_off += clen;
            min_search = best_off + clen;
        } else {
            min_search = best_off + 1;
        }
    }
    p.curve_used = next_off;
}

// Cancels all scheduled events whose timestamp is `>= start_time_s`.
fn cancel_scheduled_values(p: AudioParamStepper&, start_time_s: f64) {
    guard dsp_is_finite(start_time_s) else { return; }
    var keep: i64 = 0;
    for i in 0..p.event_count {
        if p.events[i].time_s < start_time_s {
            p.events[keep] = p.events[i];
            keep += 1;
        }
    }
    p.event_count = keep;
    audioparam_compact_curves(p);
}

inline fn audioparam_eval_target(target: f64, v0: f64, t0: f64, tau: f64, t: f64) -> f64 {
    if tau <= 0.0 || t <= t0 {
        return if t >= t0 && tau <= 0.0 { target } else { v0 };
    }
    let decay = dsp_exp2(-(t - t0) * DSP_INV_LN2 / tau);
    return target + (v0 - target) * decay;
}

inline fn audioparam_eval_ramp(
    kind: AudioParamEventKind,
    v0:   f64,
    v1:   f64,
    t0:   f64,
    t1:   f64,
    t:    f64,
) -> f64 {
    if t <= t0 || t1 <= t0 {
        return v0;
    }
    let p = (t - t0) / (t1 - t0);
    if kind == AudioParamEventKind.LinearRamp {
        return v0 + (v1 - v0) * p;
    }
    // ExponentialRamp: hold v0 if sign crosses or v0 == 0, matching Web Audio spec.
    if v0 == 0.0 || (v0 > 0.0) != (v1 > 0.0) {
        return v0;
    }
    return v0 * dsp_exp2(p * dsp_log2(v1 / v0));
}

checkfree inline fn audioparam_eval_curve(
    curve_pool: const f32[:],
    ev:         const AudioParamEvent&,
    t:          f64,
) -> f64 {
    let clen = ev.curve_len;
    let off = ev.curve_offset;
    let last_idx = off + clen - 1;
    guard clen >= 2 && off >= 0 && off < curve_pool.len
        && last_idx >= off && last_idx < curve_pool.len && ev.time_const_s > 0.0
    else {
        return ev.value;
    }
    let pos = (clen - 1) * ((t - ev.time_s) / ev.time_const_s);
    if pos <= 0.0 {
        return curve_pool[off];
    }
    let max_idx: f64 = clen - 1;
    if pos >= max_idx {
        return curve_pool[last_idx];
    }
    var idx: i64 = pos as! i64;
    if idx < 0 { idx = 0; }
    if idx > clen - 2 { idx = clen - 2; }
    let abs_i = off + idx;
    let abs_i1 = abs_i + 1;
    guard abs_i >= 0 && abs_i < curve_pool.len && abs_i1 >= 0 && abs_i1 < curve_pool.len else {
        return ev.value;
    }
    let frac = pos - idx;
    let y0: f64 = curve_pool[abs_i];
    let y1: f64 = curve_pool[abs_i1];
    return y0 + frac * (y1 - y0);
}

checkfree fn audioparam_eval_raw(p: const AudioParamStepper&, time_s: f64) -> f64 {
    let t = nodes_finite_f64(time_s, 0.0);
    var count = p.event_count;
    if count < 0 { count = 0; }
    if count > AUDIO_PARAM_MAX_EVENTS { count = AUDIO_PARAM_MAX_EVENTS; }
    var prev_time:   f64  = 0.0;
    var prev_val:    f64  = p.base_value;
    var active_targ: bool = false;
    var targ_val:    f64  = 0.0;
    var targ_v0:     f64  = 0.0;
    var targ_t0:     f64  = 0.0;
    var targ_tau:    f64  = 0.0;

    for i in 0..count {
        let ev = p.events[i];
        if ev.kind == AudioParamEventKind.LinearRamp || ev.kind == AudioParamEventKind.ExponentialRamp {
            let t0 = if i == 0 { ev.anchor_time } else { prev_time };
            let v0 = if i == 0 { ev.anchor_value } else { prev_val };
            active_targ = false;
            if t < ev.time_s {
                return audioparam_eval_ramp(ev.kind, v0, ev.value, t0, ev.time_s, t);
            }
            prev_time = ev.time_s;
            prev_val = ev.value;
            continue;
        }

        if t < ev.time_s {
            if active_targ {
                return audioparam_eval_target(targ_val, targ_v0, targ_t0, targ_tau, t);
            }
            return prev_val;
        }

        if active_targ {
            prev_val = audioparam_eval_target(targ_val, targ_v0, targ_t0, targ_tau, ev.time_s);
            active_targ = false;
        }

        if ev.kind == AudioParamEventKind.SetValue {
            prev_time = ev.time_s;
            prev_val = ev.value;
        } else if ev.kind == AudioParamEventKind.ValueCurve {
            let end_t = ev.time_s + ev.time_const_s;
            let curve_limit = if i + 1 < count { min(end_t, p.events[i + 1].time_s) } else { end_t };
            if t < curve_limit {
                return audioparam_eval_curve(p.curve_pool[..], ev, t);
            }
            prev_time = curve_limit;
            prev_val = if curve_limit < end_t {
                audioparam_eval_curve(p.curve_pool[..], ev, curve_limit)
            } else {
                ev.value
            };
        } else {
            active_targ = true;
            targ_val = ev.value;
            targ_v0 = prev_val;
            targ_t0 = ev.time_s;
            targ_tau = ev.time_const_s;
            prev_time = ev.time_s;
        }
    }

    if active_targ {
        return audioparam_eval_target(targ_val, targ_v0, targ_t0, targ_tau, t);
    }
    return prev_val;
}

// Evaluates the automated parameter value at `time_s`, clamped to `[p.min_value, p.max_value]`.
checkfree inline fn value_at(p: const AudioParamStepper&, time_s: f64) -> f64 {
    return audioparam_clamp(p, audioparam_eval_raw(p, time_s));
}

// Cancels events starting after `cancel_time_s` and holds the active ramp/curve/target value.
fn cancel_and_hold_at_time(p: AudioParamStepper&, cancel_time_s: f64) -> bool {
    guard dsp_is_finite(cancel_time_s) && cancel_time_s >= 0.0 else {
        return false;
    }
    let raw_hold = audioparam_eval_raw(p, cancel_time_s);
    var keep: i64 = 0;
    var truncated_ramp = false;
    for i in 0..p.event_count {
        let ev = p.events[i];
        if ev.time_s < cancel_time_s {
            p.events[keep] = ev;
            keep += 1;
        } else if !truncated_ramp
            && (ev.kind == AudioParamEventKind.LinearRamp || ev.kind == AudioParamEventKind.ExponentialRamp)
        {
            p.events[keep] = ev;
            p.events[keep].time_s = cancel_time_s;
            p.events[keep].value = raw_hold;
            keep += 1;
            truncated_ramp = true;
            break;
        } else {
            break;
        }
    }
    p.event_count = keep;
    audioparam_compact_curves(p);
    if !truncated_ramp {
        return p.set_value_at_time(audioparam_clamp(p, raw_hold), cancel_time_s);
    }
    return true;
}

// Evaluates `out_values.len` sample-accurate automation values starting at `start_time_s`,
// updating `p.value` to the final sample without mutating `p.current_frame`.
checkfree fn render_block_at(p: AudioParamStepper&, start_time_s: f64, out_values: f32[:]) -> i64 {
    let n = out_values.len;
    guard n > 0 && dsp_is_finite(p.sample_rate) && p.sample_rate > 0.0 else {
        return 0;
    }
    if p.event_count <= 0 {
        let cv = audioparam_clamp(p, p.base_value) as f32;
        for i in 0..n {
            out_values[i] = cv;
        }
        p.value = cv;
        return n;
    }
    let t0 = max(nodes_finite_f64(start_time_s, 0.0), 0.0);
    let dt = 1.0 / p.sample_rate;
    var last: f64 = p.value;
    for i in 0..n {
        last = p.value_at(t0 + i * dt);
        out_values[i] = last as f32;
    }
    p.value = last;
    return n;
}

// Renders `out_values.len` sample-accurate values (typically 128 frames) from `p.current_frame`
// and advances `p.current_frame` by the frames written.
//
// Example:
//   var block: f32[128] = [0.0; 128];
//   let n = ap.render_block(block);
checkfree fn render_block(p: AudioParamStepper&, out_values: f32[:]) -> i64 {
    guard out_values.len > 0 && dsp_is_finite(p.sample_rate) && p.sample_rate > 0.0 else {
        return 0;
    }
    let start_t = p.current_frame / p.sample_rate;
    let written = p.render_block_at(start_t, out_values);
    p.current_frame += written;
    return written;
}
