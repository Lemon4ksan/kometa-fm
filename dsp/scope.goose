// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation phosphor oscilloscope trigger (Schmitt-trigger
// rising zero-crossing with hysteresis) and streaming tape-timeline min/max
// waveform envelope decimator (`x86_64`, `arm64`, and `wasm32`).
namespace kometa_dsp;

import std;
import .math;

// Ring buffer capacity for the phosphor oscilloscope (must be a power of two).
const SCOPE_RING_CAP: i64 = 4096;

// Bitmask for power-of-two ring wrap (`SCOPE_RING_CAP - 1`).
const SCOPE_RING_MASK: i64 = 4095;

// Maximum single-frame oscilloscope capture length in samples.
const SCOPE_MAX_CAPTURE_LEN: i64 = 2048;

// Default Schmitt-trigger arming hysteresis threshold (negative dip `<= -0.02`).
const SCOPE_DEFAULT_HYSTERESIS: f32 = 0.02;

// Default samples per envelope bucket (4 buckets/sec at 48 kHz; 28.8 KB per 60 min).
const SCOPE_DEFAULT_BUCKET_SAMPLES: i64 = 12000;

const SCOPE_SAMPLE_MIN:  f32 = -1.0;
const SCOPE_SAMPLE_MAX:  f32 = 1.0;
const SCOPE_QUANT_SCALE: f32 = 127.0;
const SCOPE_QUANT_MIN:   i64 = -127;
const SCOPE_QUANT_MAX:   i64 = 127;

// Zero-allocation 4096-sample ring buffer for the phosphor oscilloscope.
struct ScopeBuffer {
    samples:    f32[4096] = [0.0; 4096],
    write_pos:  i64       = 0,
    filled:     i64       = 0,
    hysteresis: f32       = SCOPE_DEFAULT_HYSTERESIS,
}

// Compact 2-byte quantized min/max waveform envelope bucket (`[-127, 127]`).
struct ScopePeakPair {
    min_q: i8 = 0,
    max_q: i8 = 0,
}

// Streaming min/max waveform envelope decimator for a scrubbable 60-minute DVR bar.
struct ScopeEnvelope {
    bucket_samples: i64 = SCOPE_DEFAULT_BUCKET_SAMPLES,
    cur_min:        f32 = SCOPE_SAMPLE_MAX,
    cur_max:        f32 = SCOPE_SAMPLE_MIN,
    cur_count:      i64 = 0,
}

// Pushes sanitized mono `f32` PCM samples into the 4096-sample oscilloscope ring buffer.
// Non-finite values (`NaN`, `+/-Inf`) are mapped to `0.0` and finite values clamped to `[-1.0, 1.0]`.
//
// Example:
//     var sb = kometa_dsp::ScopeBuffer { .. };
//     let pcm: f32[4] = [-0.5, -0.1, 0.2, 0.6];
//     sb.push_mono(pcm);
checkfree fn push_mono(sb: ScopeBuffer&, pcm: const f32[:]) {
    var pos = sb.write_pos % SCOPE_RING_CAP;
    for s in pcm {
        sb.samples[pos % SCOPE_RING_CAP] = dsp_sanitize_f32(s, SCOPE_SAMPLE_MIN, SCOPE_SAMPLE_MAX);
        pos = (pos + 1) & SCOPE_RING_MASK;
    }
    sb.write_pos = pos;
    let cur_filled = clamp(sb.filled, 0, SCOPE_RING_CAP);
    let room = SCOPE_RING_CAP - cur_filled;
    sb.filled = cur_filled + min(pcm.len, room);
}

// Downmixes interleaved stereo PCM `(L, R)` as `(L + R) * 0.5` into the oscilloscope ring buffer.
// Each channel is sanitized independently before averaging; a trailing unpaired sample is ignored.
//
// Example:
//     var sb = kometa_dsp::ScopeBuffer { .. };
//     let stereo: f32[4] = [0.8, -0.2, -0.4, -0.4];
//     sb.push_stereo_downmix(stereo); // pushes [0.3, -0.4]
checkfree fn push_stereo_downmix(sb: ScopeBuffer&, interleaved_pcm: const f32[:]) {
    var pos = sb.write_pos % SCOPE_RING_CAP;
    var left: f32 = 0.0;
    var have_left = false;
    var frames: i64 = 0;

    for s in interleaved_pcm {
        let clean = dsp_sanitize_f32(s, SCOPE_SAMPLE_MIN, SCOPE_SAMPLE_MAX);
        if !have_left {
            left = clean;
            have_left = true;
        } else {
            sb.samples[pos % SCOPE_RING_CAP] = (left + clean) * 0.5;
            pos = (pos + 1) & SCOPE_RING_MASK;
            frames += 1;
            have_left = false;
        }
    }

    sb.write_pos = pos;
    let cur_filled = clamp(sb.filled, 0, SCOPE_RING_CAP);
    let room = SCOPE_RING_CAP - cur_filled;
    sb.filled = cur_filled + min(frames, room);
}

// Splits interleaved stereo PCM `(L, R)` into separate Left and Right oscilloscope ring buffers.
// Each channel is sanitized to `[-1.0, 1.0]`; a trailing unpaired sample is ignored.
//
// Example:
//     var sb_l = kometa_dsp::ScopeBuffer { .. };
//     var sb_r = kometa_dsp::ScopeBuffer { .. };
//     let stereo: f32[4] = [0.8, -0.2, -0.4, 0.4];
//     sb_l.push_stereo_split(sb_r, stereo);
checkfree fn push_stereo_split(sb_l: ScopeBuffer&, sb_r: ScopeBuffer&, interleaved_pcm: const f32[:]) {
    let frames = interleaved_pcm.len / 2;
    guard frames > 0 && frames * 2 <= interleaved_pcm.len else { return; }
    var pos_l = sb_l.write_pos % SCOPE_RING_CAP;
    var pos_r = sb_r.write_pos % SCOPE_RING_CAP;
    for f in 0..frames {
        let si = f * 2;
        sb_l.samples[pos_l % SCOPE_RING_CAP] = dsp_sanitize_f32(interleaved_pcm[si], SCOPE_SAMPLE_MIN, SCOPE_SAMPLE_MAX);
        sb_r.samples[pos_r % SCOPE_RING_CAP] = dsp_sanitize_f32(interleaved_pcm[si + 1], SCOPE_SAMPLE_MIN, SCOPE_SAMPLE_MAX);
        pos_l = (pos_l + 1) & SCOPE_RING_MASK;
        pos_r = (pos_r + 1) & SCOPE_RING_MASK;
    }
    sb_l.write_pos = pos_l;
    sb_r.write_pos = pos_r;
    let filled_l = clamp(sb_l.filled, 0, SCOPE_RING_CAP);
    let filled_r = clamp(sb_r.filled, 0, SCOPE_RING_CAP);
    sb_l.filled = filled_l + min(frames, SCOPE_RING_CAP - filled_l);
    sb_r.filled = filled_r + min(frames, SCOPE_RING_CAP - filled_r);
}

// Searches backwards in `[1 .. newest_start]` for the most recent rising zero-crossing
// (`prev < 0.0 && cur >= 0.0`) whose preceding negative excursion dipped `<= -hyst`.
// Returns `(offset, found)`.
checkfree fn scope_find_rising_trigger_status(
    sb:           const ScopeBuffer&,
    base:         i64,
    newest_start: i64,
    hyst:         f32,
) -> i64, bool {
    let neg_thresh = -hyst;
    var t = newest_start;
    while t >= 1 {
        let cur = sb.samples[(base + t) % SCOPE_RING_CAP];
        let prev = sb.samples[(base + t - 1) % SCOPE_RING_CAP];
        if prev < 0.0 && cur >= 0.0 {
            var k = t - 1;
            while k >= 0 {
                let v = sb.samples[(base + k) % SCOPE_RING_CAP];
                if v >= 0.0 {
                    break;
                }
                if v <= neg_thresh {
                    return t, true;
                }
                k -= 1;
            }
            t = k;
        } else {
            t -= 1;
        }
    }
    return newest_start, false;
}

// Searches backwards in `[1 .. newest_start]` for the most recent rising zero-crossing
// (`prev < 0.0 && cur >= 0.0`) whose preceding negative excursion dipped `<= -hyst`.
// Returns `newest_start` as a fallback when no armed rising crossing is found.
checkfree fn scope_find_rising_trigger(sb: const ScopeBuffer&, base: i64, newest_start: i64, hyst: f32) -> i64 {
    let off, _ = scope_find_rising_trigger_status(sb, base, newest_start, hyst);
    return off;
}

// Copies `out_wave.len` sequential samples from the oscilloscope ring starting at `start_idx`.
checkfree fn scope_copy_ring_frame(sb: const ScopeBuffer&, start_idx: i64, out_wave: f32[:]) {
    for i in 0..out_wave.len {
        out_wave[i] = sb.samples[(start_idx + i) % SCOPE_RING_CAP];
    }
}

// Captures a phase-locked oscilloscope frame of `out_wave.len` samples from `sb`.
//
// Validates `0 < out_wave.len <= 2048` and `sb.filled >= out_wave.len`.
// Searches backwards for the most recent rising zero-crossing armed by Schmitt
// hysteresis (`<= -sb.hysteresis` then `< 0.0` to `>= 0.0`). Falls back gracefully
// to the latest `out_wave.len` samples when no armed rising crossing exists
// (e.g., silence or DC offset).
//
// Example:
//     var frame: f32[256] = [0.0; 256];
//     let ok = sb.capture_triggered(frame);
checkfree fn capture_triggered(sb: const ScopeBuffer&, out_wave: f32[:]) -> bool {
    let n = out_wave.len;
    guard n > 0 && n <= SCOPE_MAX_CAPTURE_LEN else {
        return false;
    }
    let filled = clamp(sb.filled, 0, SCOPE_RING_CAP);
    guard filled >= n else {
        return false;
    }

    let base = (sb.write_pos - filled) % SCOPE_RING_CAP;
    let newest_start = filled - n;
    let hyst: f32 = if dsp_is_finite_f32(sb.hysteresis) {
        clamp(sb.hysteresis, 0.0, SCOPE_SAMPLE_MAX)
    } else {
        SCOPE_DEFAULT_HYSTERESIS
    };
    let trigger_offset = scope_find_rising_trigger(sb, base, newest_start, hyst);
    let start_idx = (base + trigger_offset) % SCOPE_RING_CAP;
    scope_copy_ring_frame(sb, start_idx, out_wave);
    return true;
}

// Captures phase-locked stereo oscilloscope frames using Left (or Right fallback) trigger
// so inter-channel phase between `out_l` and `out_r` is preserved.
checkfree fn capture_triggered_stereo(
    sb_l:  const ScopeBuffer&,
    sb_r:  const ScopeBuffer&,
    out_l: f32[:],
    out_r: f32[:],
) -> bool {
    let n = out_l.len;
    guard n > 0 && n <= SCOPE_MAX_CAPTURE_LEN && out_r.len == n else {
        return false;
    }
    let filled_l = clamp(sb_l.filled, 0, SCOPE_RING_CAP);
    let filled_r = clamp(sb_r.filled, 0, SCOPE_RING_CAP);
    guard filled_l >= n && filled_r >= n else {
        return false;
    }

    let base_l = (sb_l.write_pos - filled_l) % SCOPE_RING_CAP;
    let base_r = (sb_r.write_pos - filled_r) % SCOPE_RING_CAP;
    let newest_l = filled_l - n;
    let newest_r = filled_r - n;
    let hyst: f32 = if dsp_is_finite_f32(sb_l.hysteresis) {
        clamp(sb_l.hysteresis, 0.0, SCOPE_SAMPLE_MAX)
    } else {
        SCOPE_DEFAULT_HYSTERESIS
    };

    let trig_off, found = scope_find_rising_trigger_status(sb_l, base_l, newest_l, hyst);
    var back_off = newest_l - trig_off;
    if !found {
        let r_off, r_found = scope_find_rising_trigger_status(sb_r, base_r, newest_r, hyst);
        if r_found {
            back_off = newest_r - r_off;
        }
    }
    let start_l = (base_l + clamp(newest_l - back_off, 0, newest_l)) % SCOPE_RING_CAP;
    let start_r = (base_r + clamp(newest_r - back_off, 0, newest_r)) % SCOPE_RING_CAP;
    scope_copy_ring_frame(sb_l, start_l, out_l);
    scope_copy_ring_frame(sb_r, start_r, out_r);
    return true;
}

// Quantizes a float PCM sample into `[-127, 127]` (`round(clamp(v, -1.0, 1.0) * 127.0)`).
inline fn scope_quantize_sample(v: f32) -> i8 {
    let clean = dsp_sanitize_f32(v, SCOPE_SAMPLE_MIN, SCOPE_SAMPLE_MAX);
    let scaled = clean * SCOPE_QUANT_SCALE;
    let rounded: i64 = if scaled >= 0.0 {
        (scaled + 0.5) as! i64
    } else {
        (scaled - 0.5) as! i64
    };
    return clamp(rounded, SCOPE_QUANT_MIN, SCOPE_QUANT_MAX) as i8;
}

// Initializes a streaming waveform envelope decimator with `bucket_samples` per
// quantized `ScopePeakPair` bucket. Rejects `bucket_samples <= 0`.
//
// Example:
//     var env, ok = kometa_dsp::scope_envelope_init(12000);
//     assert(ok);
fn scope_envelope_init(bucket_samples: i64) -> ScopeEnvelope, bool {
    guard bucket_samples > 0 else {
        return ScopeEnvelope {
            bucket_samples: 0,
            cur_min:        SCOPE_SAMPLE_MAX,
            cur_max:        SCOPE_SAMPLE_MIN,
            cur_count:      0,
        }, false;
    }
    return ScopeEnvelope {
        bucket_samples: bucket_samples,
        cur_min:        SCOPE_SAMPLE_MAX,
        cur_max:        SCOPE_SAMPLE_MIN,
        cur_count:      0,
    }, true;
}

// Streams mono PCM samples into `env`, emitting quantized min/max `ScopePeakPair`
// buckets into `out_peaks` (up to `out_peaks.len`) and returning the number of
// emitted buckets. Non-finite samples are sanitized to `0.0`.
//
// Example:
//     var peaks: kometa_dsp::ScopePeakPair[16] = [kometa_dsp::ScopePeakPair { .. }; 16];
//     let n = env.feed(pcm, peaks);
checkfree fn feed(
    env:       ScopeEnvelope&,
    mono_pcm:  const f32[:],
    out_peaks: ScopePeakPair[:],
) -> i64 {
    let bucket_samples = env.bucket_samples;
    guard bucket_samples > 0 else {
        return 0;
    }

    var cur_min = env.cur_min;
    var cur_max = env.cur_max;
    var cur_count = env.cur_count;
    if cur_count < 0 || cur_count >= bucket_samples {
        cur_min = SCOPE_SAMPLE_MAX;
        cur_max = SCOPE_SAMPLE_MIN;
        cur_count = 0;
    }

    var emitted: i64 = 0;
    for s in mono_pcm {
        let clean = dsp_sanitize_f32(s, SCOPE_SAMPLE_MIN, SCOPE_SAMPLE_MAX);
        if cur_count == 0 {
            cur_min = clean;
            cur_max = clean;
        } else {
            cur_min = min(cur_min, clean);
            cur_max = max(cur_max, clean);
        }
        cur_count += 1;

        if cur_count >= bucket_samples {
            if emitted >= 0 && emitted < out_peaks.len {
                out_peaks[emitted] = ScopePeakPair {
                    min_q: scope_quantize_sample(cur_min),
                    max_q: scope_quantize_sample(cur_max),
                };
                emitted += 1;
            }
            cur_min = SCOPE_SAMPLE_MAX;
            cur_max = SCOPE_SAMPLE_MIN;
            cur_count = 0;
        }
    }

    env.cur_min = cur_min;
    env.cur_max = cur_max;
    env.cur_count = cur_count;
    return emitted;
}

// Emits the partial final bucket accumulated in `env` if `cur_count > 0` and resets
// the accumulator. Returns `(ScopePeakPair {}, false)` when no partial samples remain.
//
// Example:
//     let tail, has_tail = env.flush();
fn flush(env: ScopeEnvelope&) -> ScopePeakPair, bool {
    guard env.cur_count > 0 else {
        env.cur_min = SCOPE_SAMPLE_MAX;
        env.cur_max = SCOPE_SAMPLE_MIN;
        env.cur_count = 0;
        return ScopePeakPair { .. }, false;
    }
    let pair = ScopePeakPair {
        min_q: scope_quantize_sample(env.cur_min),
        max_q: scope_quantize_sample(env.cur_max),
    };
    env.cur_min = SCOPE_SAMPLE_MAX;
    env.cur_max = SCOPE_SAMPLE_MIN;
    env.cur_count = 0;
    return pair, true;
}
