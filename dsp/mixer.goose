// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Freestanding pure-Goose zero-allocation stereo PCM mixer and 4-point cubic
// Hermite / Catmull-Rom streaming stereo resampler (`x86_64`, `arm64`, `wasm32`).
namespace kometa_dsp;

import std;
import .math;

// Interleaved stereo channel count used by the mixer and resampler.
const MIXER_CHANNELS: i64 = 2;

// Normalized PCM clipping bounds applied by `MixerClipMode.HardClamp`.
const MIXER_CLIP_LO: f32 = -1.0;
const MIXER_CLIP_HI: f32 = 1.0;

// Supported resampler sample rate bounds (Hz) and default rate.
const RESAMPLER_MIN_RATE:     u32 = 8000;
const RESAMPLER_MAX_RATE:     u32 = 192000;
const RESAMPLER_DEFAULT_RATE: u32 = 48000;

// Number of input stereo frames needed to prime the 4-point Hermite window
// `[x[0], x[0], x[1], x[2]]` for zero-phase-delay interpolation starting at `x[0]`.
const RESAMPLER_PRIME_FRAMES: i64 = 3;

// Output limiting mode applied across the stereo mix bus in `mixer_finalize`.
enum MixerClipMode {
    HardClamp,
    SoftTanh,
}

// Per-source linear gain ramp state for click-free volume updates and crossfades.
struct MixerGainRamp {
    current:          f32 = 1.0,
    target:           f32 = 1.0,
    step:             f32 = 0.0,
    remaining_frames: i64 = 0,
}

// Streaming 4-point Catmull-Rom cubic Hermite stereo resampler state.
struct StereoResampler {
    in_rate:     u32    = RESAMPLER_DEFAULT_RATE,
    out_rate:    u32    = RESAMPLER_DEFAULT_RATE,
    step_ratio:  f64    = 1.0,
    frac_pos:    f64    = 0.0,
    hist_l:      f32[4] = [0.0; 4],
    hist_r:      f32[4] = [0.0; 4],
    primed:      bool   = false,
    prime_count: i64    = 0,
}

// Frame accounting returned by a streaming `resampler_process_stereo` step.
struct ResampleResult {
    in_frames_consumed: i64 = 0,
    out_frames_written: i64 = 0,
}

// Returns `x` when finite, or `0.0` for NaN and +/-Inf.
inline fn mixer_finite_or_zero(x: f32) -> f32 {
    return if dsp_is_finite_f32(x) { x } else { 0.0 };
}

// Advances a gain ramp by one stereo frame with monotonic clamping to `r.target`.
inline fn mixer_ramp_next_gain(r: MixerGainRamp&) -> f32 {
    if r.remaining_frames <= 0 {
        return mixer_finite_or_zero(r.current);
    }
    r.remaining_frames -= 1;
    if r.remaining_frames == 0 {
        r.current = mixer_finite_or_zero(r.target);
        r.step = 0.0;
        return r.current;
    }
    r.current = mixer_finite_or_zero(r.current) + mixer_finite_or_zero(r.step);
    if r.step > 0.0 && r.current > r.target {
        r.current = r.target;
    } else if r.step < 0.0 && r.current < r.target {
        r.current = r.target;
    }
    return r.current;
}

// Schedules a smooth linear gain ramp toward `target_gain` over `ramp_frames` stereo frames.
// If `ramp_frames <= 0`, snaps immediately to `target_gain`. Non-finite gains are sanitized to `0.0`.
//
// Example:
//   var ramp = MixerGainRamp { current: 0.0, .. };
//   mixer_ramp_set_target(ramp, 1.0, 100);
fn mixer_ramp_set_target(r: MixerGainRamp&, target_gain: f32, ramp_frames: i64) {
    let clean_target = mixer_finite_or_zero(target_gain);
    r.current = mixer_finite_or_zero(r.current);
    if ramp_frames <= 0 {
        r.current = clean_target;
        r.target = clean_target;
        r.step = 0.0;
        r.remaining_frames = 0;
        return;
    }
    r.target = clean_target;
    r.step = ((clean_target as f64 - r.current as f64) / (ramp_frames as f64)) as f32;
    r.remaining_frames = ramp_frames;
}

// Zeroes all samples in the output mix buffer `dst`.
//
// Example:
//   var bus: f32[256] = [1.0; 256];
//   mixer_clear(bus);
checkfree fn mixer_clear(dst: f32[:]) {
    for &sample in dst {
        sample = 0.0;
    }
}

// Accumulates `frames` stereo frames from `src` into `dst` with a constant finite gain.
fn mixer_accumulate_constant(dst: f32[:], src: const f32[:], frames: i64, gain: f32) {
    guard gain != 0.0 else { return; }
    for f in frames {
        let idx = f * MIXER_CHANNELS;
        dst[idx] += mixer_finite_or_zero(src[idx]) * gain;
        dst[idx + 1] += mixer_finite_or_zero(src[idx + 1]) * gain;
    }
}

// Accumulates `frames` stereo frames from `src` into `dst`, stepping `ramp` once per frame.
fn mixer_accumulate_ramped(dst: f32[:], src: const f32[:], frames: i64, ramp: MixerGainRamp&) {
    for f in frames {
        let gain = mixer_ramp_next_gain(ramp);
        let idx = f * MIXER_CHANNELS;
        dst[idx] += mixer_finite_or_zero(src[idx]) * gain;
        dst[idx + 1] += mixer_finite_or_zero(src[idx + 1]) * gain;
    }
}

// Mixes interleaved stereo frames from `src` into `dst`, applying `ramp` per frame.
// Processes `min(dst.len, src.len) / 2` stereo frames, sanitizes non-finite inputs to `0.0`,
// and returns the number of stereo frames mixed.
//
// Example:
//   let mixed = mixer_accumulate_stereo(mix_bus, src_pcm, ramp);
fn mixer_accumulate_stereo(dst: f32[:], src: const f32[:], ramp: MixerGainRamp&) -> i64 {
    let frames = min(dst.len, src.len) / MIXER_CHANNELS;
    guard frames > 0 else { return 0; }
    if ramp.remaining_frames <= 0 {
        mixer_accumulate_constant(dst, src, frames, mixer_finite_or_zero(ramp.current));
    } else {
        mixer_accumulate_ramped(dst, src, frames, ramp);
    }
    return frames;
}

// Applies final output limiting (`HardClamp` to `[-1.0, 1.0]` or Padé `SoftTanh`)
// across `buf`, sanitizing any NaN or +/-Inf samples to `0.0`.
//
// Example:
//   mixer_finalize(mix_bus, MixerClipMode.SoftTanh);
checkfree fn mixer_finalize(buf: f32[:], mode: MixerClipMode) {
    match mode {
        HardClamp => {
            for &sample in buf {
                sample = dsp_sanitize_f32(sample, MIXER_CLIP_LO, MIXER_CLIP_HI);
            }
        },
        SoftTanh => {
            for &sample in buf {
                sample = dsp_tanh_f32(sample);
            }
        },
    }
}

// Returns true when `rate` is within `[RESAMPLER_MIN_RATE, RESAMPLER_MAX_RATE]`.
inline fn resampler_rate_valid(rate: u32) -> bool {
    return rate >= RESAMPLER_MIN_RATE && rate <= RESAMPLER_MAX_RATE;
}

// Initializes a streaming stereo resampler for `in_rate -> out_rate` Hz.
// Returns `(StereoResampler {}, false)` when either rate is outside `[8000, 192000]`.
//
// Example:
//   var rs, ok = resampler_init(44100, 48000);
fn resampler_init(in_rate: u32, out_rate: u32) -> StereoResampler, bool {
    guard resampler_rate_valid(in_rate) && resampler_rate_valid(out_rate) else {
        return StereoResampler {}, false;
    }
    return StereoResampler {
        in_rate:     in_rate,
        out_rate:    out_rate,
        step_ratio:  (in_rate as f64) / (out_rate as f64),
        frac_pos:    0.0,
        hist_l:      [0.0; 4],
        hist_r:      [0.0; 4],
        primed:      false,
        prime_count: 0,
    }, true;
}

// Clears history and fractional phase back to initial state while preserving sample rates.
//
// Example:
//   resampler_reset(rs);
fn resampler_reset(rs: StereoResampler&) {
    rs.frac_pos = 0.0;
    rs.hist_l = [0.0; 4];
    rs.hist_r = [0.0; 4];
    rs.primed = false;
    rs.prime_count = 0;
}

// Evaluates 4-point Catmull-Rom cubic Hermite interpolation between `y1` (`t = 0`) and `y2` (`t = 1`).
//
// Example:
//   resampler_hermite4(0.0, 0.25, 0.75, 1.0, 0.5) ~= 0.5
inline fn resampler_hermite4(y0: f32, y1: f32, y2: f32, y3: f32, t: f32) -> f32 {
    let c0: f32 = y1;
    let c1: f32 = 0.5 * (y2 - y0);
    let c2: f32 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3;
    let c3: f32 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2);
    return ((c3 * t + c2) * t + c1) * t + c0;
}

// Shifts one sanitized stereo frame `(l, r)` into the 4-frame sliding history window.
inline fn resampler_push_history(rs: StereoResampler&, l: f32, r: f32) {
    rs.hist_l[0] = rs.hist_l[1];
    rs.hist_l[1] = rs.hist_l[2];
    rs.hist_l[2] = rs.hist_l[3];
    rs.hist_l[3] = l;
    rs.hist_r[0] = rs.hist_r[1];
    rs.hist_r[1] = rs.hist_r[2];
    rs.hist_r[2] = rs.hist_r[3];
    rs.hist_r[3] = r;
}

// Feeds one sanitized stereo frame during initial 3-frame priming so the 4-point
// window starts at `[x[0], x[0], x[1], x[2]]` with zero phase delay at `x[0]`.
inline fn resampler_prime_frame(rs: StereoResampler&, l: f32, r: f32) {
    if rs.prime_count <= 0 {
        rs.hist_l = [l, l, l, l];
        rs.hist_r = [r, r, r, r];
        rs.prime_count = 1;
        return;
    }
    if rs.prime_count == 1 {
        rs.hist_l[2] = l;
        rs.hist_l[3] = l;
        rs.hist_r[2] = r;
        rs.hist_r[3] = r;
        rs.prime_count = 2;
        return;
    }
    rs.hist_l[3] = l;
    rs.hist_r[3] = r;
    rs.prime_count = RESAMPLER_PRIME_FRAMES;
    rs.primed = true;
}

// Fast path for unity resampling (`in_rate == out_rate` and `frac_pos == 0.0`).
fn resampler_copy_unity(
    rs:      StereoResampler&,
    in_pcm:  const f32[:],
    out_pcm: f32[:],
    frames:  i64,
) -> ResampleResult {
    for f in frames {
        let idx = f * MIXER_CHANNELS;
        let l = mixer_finite_or_zero(in_pcm[idx]);
        let r = mixer_finite_or_zero(in_pcm[idx + 1]);
        out_pcm[idx] = l;
        out_pcm[idx + 1] = r;
        resampler_push_history(rs, l, r);
    }
    if frames > 0 {
        rs.primed = true;
        rs.prime_count = RESAMPLER_PRIME_FRAMES;
    }
    return ResampleResult {
        in_frames_consumed: frames,
        out_frames_written: frames,
    };
}

// Advances the streaming stereo resampler over interleaved `in_pcm`, writing resampled
// stereo frames into `out_pcm`. Chunk-size invariant across arbitrary splits (including 1-frame chunks).
//
// Example:
//   let res = resampler_process_stereo(rs, in_pcm, out_pcm);
fn resampler_process_stereo(
    rs:      StereoResampler&,
    in_pcm:  const f32[:],
    out_pcm: f32[:],
) -> ResampleResult {
    guard dsp_is_finite(rs.step_ratio) && rs.step_ratio > 0.0 else {
        return ResampleResult {};
    }
    guard dsp_is_finite(rs.frac_pos) && rs.frac_pos >= 0.0 else {
        rs.frac_pos = 0.0;
        return ResampleResult {};
    }

    let in_frames = in_pcm.len / MIXER_CHANNELS;
    let out_frames = out_pcm.len / MIXER_CHANNELS;
    guard out_frames > 0 else {
        return ResampleResult {};
    }

    if rs.in_rate == rs.out_rate && rs.frac_pos == 0.0 {
        return resampler_copy_unity(rs, in_pcm, out_pcm, min(in_frames, out_frames));
    }

    var in_idx: i64 = 0;
    while !rs.primed {
        if in_idx >= in_frames {
            return ResampleResult {
                in_frames_consumed: in_idx,
                out_frames_written: 0,
            };
        }
        let src_off = in_idx * MIXER_CHANNELS;
        let l = mixer_finite_or_zero(in_pcm[src_off]);
        let r = mixer_finite_or_zero(in_pcm[src_off + 1]);
        resampler_prime_frame(rs, l, r);
        in_idx += 1;
    }

    var out_idx: i64 = 0;
    while out_idx < out_frames {
        while rs.frac_pos >= 1.0 {
            if in_idx >= in_frames {
                return ResampleResult {
                    in_frames_consumed: in_idx,
                    out_frames_written: out_idx,
                };
            }
            let src_off = in_idx * MIXER_CHANNELS;
            let l = mixer_finite_or_zero(in_pcm[src_off]);
            let r = mixer_finite_or_zero(in_pcm[src_off + 1]);
            resampler_push_history(rs, l, r);
            in_idx += 1;
            rs.frac_pos -= 1.0;
        }

        let t: f32 = rs.frac_pos as f32;
        let dst_off = out_idx * MIXER_CHANNELS;
        out_pcm[dst_off] = resampler_hermite4(rs.hist_l[0], rs.hist_l[1], rs.hist_l[2], rs.hist_l[3], t);
        out_pcm[dst_off + 1] = resampler_hermite4(rs.hist_r[0], rs.hist_r[1], rs.hist_r[2], rs.hist_r[3], t);
        out_idx += 1;
        rs.frac_pos += rs.step_ratio;
    }

    return ResampleResult {
        in_frames_consumed: in_idx,
        out_frames_written: out_idx,
    };
}
