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

// Frame accounting returned by a streaming `StereoResampler.process_stereo` or
// `StereoResampler.resample_to_planar` step.
struct ResampleResult {
    in_frames_consumed: i64 = 0,
    out_frames_written: i64 = 0,
}

enum ResampleOutLayout {
    Interleaved,
    Planar,
}

// Returns `x` when finite, or `0.0` for NaN and +/-Inf.
inline fn mixer_finite_or_zero(x: f32) -> f32 {
    return if dsp_is_finite_f32(x) { x } else { 0.0 };
}

// Advances a gain ramp by one stereo frame with monotonic clamping to `r.target`.
inline fn next_gain(r: MixerGainRamp&) -> f32 {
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
//   ramp.set_target(1.0, 100);
fn set_target(r: MixerGainRamp&, target_gain: f32, ramp_frames: i64) {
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
    r.step = ((clean_target as f64 - r.current) / ramp_frames) as f32;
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
        let gain = ramp.next_gain();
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
        step_ratio:  (in_rate as f64) / out_rate,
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
//   rs.reset();
fn reset(rs: StereoResampler&) {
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

// Deinterleaves `interleaved` PCM (`channels >= 1`) into planar `left` and `right` slices,
// sanitizing non-finite samples to `0.0` and returning the number of frames written.
//
// - `channels == 1`: copies mono samples into `left` (and mirrors into `right` when `right.len > 0`).
// - `channels >= 2`: extracts channel 0 into `left` and channel 1 into `right`.
//
// Example:
//   let frames = dsp_interleaved_to_planar_f32(pcm, 2, left_ch, right_ch);
checkfree fn dsp_interleaved_to_planar_f32(
    interleaved: const f32[:],
    channels:    i64,
    left:        f32[:],
    right:       f32[:],
) -> i64 {
    guard channels >= 1 && left.len > 0 else {
        return 0;
    }
    if channels == 1 {
        let out_max = if right.len > 0 && right.len < left.len { right.len } else { left.len };
        let frames = if interleaved.len < out_max { interleaved.len } else { out_max };
        guard frames > 0 && frames <= interleaved.len && frames <= left.len else {
            return 0;
        }
        if right.len > 0 {
            guard frames <= right.len else {
                return 0;
            }
            for f in 0..frames {
                let s = mixer_finite_or_zero(interleaved[f]);
                left[f] = s;
                right[f] = s;
            }
            return frames;
        }
        for f in 0..frames {
            left[f] = mixer_finite_or_zero(interleaved[f]);
        }
        return frames;
    }
    let in_frames = interleaved.len / channels;
    let out_max = if left.len < right.len { left.len } else { right.len };
    let frames = if in_frames < out_max { in_frames } else { out_max };
    guard frames > 0 && frames <= left.len && frames <= right.len else {
        return 0;
    }
    for f in 0..frames {
        let idx = f * channels;
        if idx >= 0 && idx < interleaved.len && idx + 1 < interleaved.len {
            left[f] = mixer_finite_or_zero(interleaved[idx]);
            right[f] = mixer_finite_or_zero(interleaved[idx + 1]);
        }
    }
    return frames;
}

struct MixerStereoSample {
    l: f32 = 0.0,
    r: f32 = 0.0,
}

checkfree inline fn resampler_read_frame(in_pcm: const f32[:], channels: i64, frame_idx: i64) -> MixerStereoSample {
    if channels == 1 {
        guard frame_idx >= 0 && frame_idx < in_pcm.len else {
            return MixerStereoSample {};
        }
        let s = mixer_finite_or_zero(in_pcm[frame_idx]);
        return MixerStereoSample { l: s, r: s };
    }
    let off = frame_idx * channels;
    guard off >= 0 && off < in_pcm.len && off + 1 < in_pcm.len else {
        return MixerStereoSample {};
    }
    return MixerStereoSample {
        l: mixer_finite_or_zero(in_pcm[off]),
        r: mixer_finite_or_zero(in_pcm[off + 1]),
    };
}

checkfree inline fn resampler_write_frame(
    layout:    ResampleOutLayout,
    out_pcm:   f32[:],
    out_left:  f32[:],
    out_right: f32[:],
    out_idx:   i64,
    l:         f32,
    r:         f32,
) {
    match layout {
        Interleaved => {
            let dst_off = out_idx * MIXER_CHANNELS;
            guard dst_off >= 0 && dst_off < out_pcm.len && dst_off + 1 < out_pcm.len else {
                return;
            }
            out_pcm[dst_off] = l;
            out_pcm[dst_off + 1] = r;
        },
        Planar => {
            guard out_idx >= 0 && out_idx < out_left.len else {
                return;
            }
            out_left[out_idx] = l;
            if out_idx < out_right.len {
                out_right[out_idx] = r;
            }
        },
    }
}

// Fast path for unity resampling (`in_rate == out_rate` and `frac_pos == 0.0`).
inline fn resampler_copy_unity(
    rs:        StereoResampler&,
    in_pcm:    const f32[:],
    channels:  i64,
    layout:    ResampleOutLayout,
    out_pcm:   f32[:],
    out_left:  f32[:],
    out_right: f32[:],
    frames:    i64,
) -> ResampleResult {
    for f in frames {
        let s = resampler_read_frame(in_pcm, channels, f);
        resampler_write_frame(layout, out_pcm, out_left, out_right, f, s.l, s.r);
        resampler_push_history(rs, s.l, s.r);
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

inline fn resampler_process_core(
    rs:        StereoResampler&,
    in_pcm:    const f32[:],
    channels:  i64,
    layout:    ResampleOutLayout,
    out_pcm:   f32[:],
    out_left:  f32[:],
    out_right: f32[:],
) -> ResampleResult {
    guard dsp_is_finite(rs.step_ratio) && rs.step_ratio > 0.0 else {
        return ResampleResult {};
    }
    guard dsp_is_finite(rs.frac_pos) && rs.frac_pos >= 0.0 else {
        rs.frac_pos = 0.0;
        return ResampleResult {};
    }
    guard channels >= 1 else {
        return ResampleResult {};
    }

    let in_frames = in_pcm.len / channels;
    let out_frames = match layout {
        Interleaved => out_pcm.len / MIXER_CHANNELS,
        Planar => if channels == 1 && out_right.len == 0 {
            out_left.len
        } else {
            min(out_left.len, out_right.len)
        },
    };
    guard out_frames > 0 else {
        return ResampleResult {};
    }

    if rs.in_rate == rs.out_rate && rs.frac_pos == 0.0 {
        return resampler_copy_unity(
            rs,
            in_pcm,
            channels,
            layout,
            out_pcm,
            out_left,
            out_right,
            min(in_frames, out_frames),
        );
    }

    var in_idx: i64 = 0;
    while !rs.primed {
        if in_idx >= in_frames {
            return ResampleResult {
                in_frames_consumed: in_idx,
                out_frames_written: 0,
            };
        }
        let s = resampler_read_frame(in_pcm, channels, in_idx);
        resampler_prime_frame(rs, s.l, s.r);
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
            let s = resampler_read_frame(in_pcm, channels, in_idx);
            resampler_push_history(rs, s.l, s.r);
            in_idx += 1;
            rs.frac_pos -= 1.0;
        }

        let t: f32 = rs.frac_pos as f32;
        let l_out = resampler_hermite4(rs.hist_l[0], rs.hist_l[1], rs.hist_l[2], rs.hist_l[3], t);
        let r_out = resampler_hermite4(rs.hist_r[0], rs.hist_r[1], rs.hist_r[2], rs.hist_r[3], t);
        resampler_write_frame(layout, out_pcm, out_left, out_right, out_idx, l_out, r_out);
        out_idx += 1;
        rs.frac_pos += rs.step_ratio;
    }

    return ResampleResult {
        in_frames_consumed: in_idx,
        out_frames_written: out_idx,
    };
}

// Advances the streaming stereo resampler over interleaved `in_pcm`, writing resampled
// stereo frames into `out_pcm`. Chunk-size invariant across arbitrary splits (including 1-frame chunks).
//
// Example:
//   let res = rs.process_stereo(in_pcm, out_pcm);
fn process_stereo(
    rs:      StereoResampler&,
    in_pcm:  const f32[:],
    out_pcm: f32[:],
) -> ResampleResult {
    return resampler_process_core(
        rs,
        in_pcm,
        MIXER_CHANNELS,
        ResampleOutLayout.Interleaved,
        out_pcm,
        out_pcm[0..0],
        out_pcm[0..0],
    );
}

// Advances the streaming resampler over `in_pcm` (`channels >= 1` interleaved stride, default `2`),
// writing resampled planar `f32` frames into `out_left` and `out_right` for Web Audio `AudioBuffer`.
// When `channels == 1` and `out_right.len == 0`, writes mono samples into `out_left` only.
//
// Example:
//   let res = rs.resample_to_planar(in_pcm, out_left, out_right, 2);
fn resample_to_planar(
    rs:        StereoResampler&,
    in_pcm:    const f32[:],
    out_left:  f32[:],
    out_right: f32[:],
    channels:  i64 = MIXER_CHANNELS,
) -> ResampleResult {
    return resampler_process_core(
        rs,
        in_pcm,
        channels,
        ResampleOutLayout.Planar,
        out_left[0..0],
        out_left,
        out_right,
    );
}
