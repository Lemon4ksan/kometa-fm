// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp scope tests ok
import std;
import kometa_dsp from "..";

fn test_make_nan_f32() -> f32 {
    var z: f32 = 0.0;
    return z / z;
}

fn test_make_inf_f32(positive: bool) -> f32 {
    var z: f32 = 0.0;
    let num: f32 = if positive { 1.0 } else { -1.0 };
    return num / z;
}

fn test_fill_sine(dst: f32[:], freq_hz: f64, sample_rate: f64, amp: f64, phase_rad: f64, start_idx: i64) {
    for i in 0..dst.len {
        let t = ((start_idx + i) as f64) / sample_rate;
        let angle = kometa_dsp::DSP_TAU * freq_hz * t + phase_rad;
        dst[i] = (amp * kometa_dsp::dsp_sin(angle)) as f32;
    }
}

fn test_triggered_sine_phase_lock() {
    assert(kometa_dsp::SCOPE_RING_CAP == 4096);
    assert(abs(kometa_dsp::SCOPE_DEFAULT_HYSTERESIS - 0.02) < 1e-6);

    let sample_rate: f64    = 48000.0;
    let freq_hz:     f64    = 440.0;
    let amp:         f64    = 0.8;
    let phases:      f64[6] = [0.0, 0.73, 1.91, 3.14159, 4.62, 5.89];

    var ref_frame: f32[256]  = [0.0; 256];
    var pcm:       f32[2048] = [0.0; 2048];

    for p_idx in 0..phases.len {
        var sb = kometa_dsp::ScopeBuffer { .. };
        test_fill_sine(pcm, freq_hz, sample_rate, amp, phases[p_idx], 0);
        kometa_dsp::scope_push_mono(sb, pcm);

        var frame: f32[256] = [0.0; 256];
        let ok = kometa_dsp::scope_capture_triggered(sb, frame);
        assert(ok);

        // Must lock right at the rising zero-crossing with positive upward slope.
        assert(frame[0] >= 0.0 && frame[0] < 0.06);
        assert(frame[1] > frame[0]);
        assert(frame[2] > frame[1]);

        if p_idx == 0 {
            for i in 0..frame.len {
                ref_frame[i] = frame[i];
            }
        } else {
            // Discrete 1-sample zero-crossing jitter at 440 Hz / 48 kHz / amp 0.8 is <= 0.047.
            for i in 0..frame.len {
                assert(abs(frame[i] - ref_frame[i]) < 0.06);
            }
        }
    }

    // Trigger lock must remain identical after wrapping past 4096 ring capacity.
    var sb_wrap = kometa_dsp::ScopeBuffer { .. };
    for chunk in 0..3 {
        test_fill_sine(pcm, freq_hz, sample_rate, amp, 2.35, chunk * 2048);
        kometa_dsp::scope_push_mono(sb_wrap, pcm);
    }
    assert(sb_wrap.filled == kometa_dsp::SCOPE_RING_CAP);
    assert(sb_wrap.write_pos == (6144 & 4095));

    var wrapped_frame: f32[256] = [0.0; 256];
    assert(kometa_dsp::scope_capture_triggered(sb_wrap, wrapped_frame));
    assert(wrapped_frame[0] >= 0.0 && wrapped_frame[0] < 0.06);
    assert(wrapped_frame[1] > wrapped_frame[0]);
    for i in 0..wrapped_frame.len {
        assert(abs(wrapped_frame[i] - ref_frame[i]) < 0.06);
    }
}

fn test_hysteresis_rejects_noise_ripples() {
    // Part A: real +/- 0.5 sine cycles ending on positive half-cycle (sample 469 ~= +0.38),
    // followed by 400 samples of trailing +/- 0.005 noise ripples.
    var sb = kometa_dsp::ScopeBuffer { .. };
    var wave: f32[470] = [0.0; 470];
    test_fill_sine(wave, 440.0, 48000.0, 0.5, 0.4, 0);
    kometa_dsp::scope_push_mono(sb, wave);

    var noise: f32[400] = [0.0; 400];
    for i in 0..noise.len {
        noise[i] = if (i & 1) == 0 { -0.005 } else { 0.005 };
    }
    kometa_dsp::scope_push_mono(sb, noise);
    assert(sb.filled == 870);

    // Trigger search starts at 870 - 128 = 742 (deep inside the +/- 0.005 noise).
    // Default hysteresis (0.02) must skip all noise crossings and lock onto the +/- 0.5 wave.
    var frame: f32[128] = [0.0; 128];
    assert(kometa_dsp::scope_capture_triggered(sb, frame));
    assert(frame[0] >= 0.0 && frame[0] < 0.05);
    assert(frame[1] > frame[0]);

    var peak_pos: f32 = 0.0;
    for i in 0..40 {
        peak_pos = max(peak_pos, frame[i]);
    }
    assert(peak_pos > 0.45);

    // Lowering hysteresis below 0.005 causes it to trigger on the trailing noise instead.
    sb.hysteresis = 0.001;
    var noisy_frame: f32[128] = [0.0; 128];
    assert(kometa_dsp::scope_capture_triggered(sb, noisy_frame));
    var max_abs_noisy: f32 = 0.0;
    for s in noisy_frame {
        max_abs_noisy = max(max_abs_noisy, abs(s));
    }
    assert(max_abs_noisy < 0.01);

    // Part B: small +/- 0.004 bounce immediately after a real armed rising crossing.
    var sb_bounce = kometa_dsp::ScopeBuffer { .. };
    var neg_trough: f32[40] = [-0.5; 40];
    let edge_bounce: f32[6] = [-0.1, 0.004, -0.004, 0.006, 0.3, 0.5];
    var pos_tail: f32[120] = [0.5; 120];
    kometa_dsp::scope_push_mono(sb_bounce, neg_trough);
    kometa_dsp::scope_push_mono(sb_bounce, edge_bounce);
    kometa_dsp::scope_push_mono(sb_bounce, pos_tail);

    var bounce_frame: f32[64] = [0.0; 64];
    assert(kometa_dsp::scope_capture_triggered(sb_bounce, bounce_frame));
    // Must lock at the true armed edge (0.004), rejecting the unarmed bounce at 0.006.
    assert(abs(bounce_frame[0] - 0.004) < 1e-6);
    assert(abs(bounce_frame[1] - (-0.004)) < 1e-6);
    assert(abs(bounce_frame[2] - 0.006) < 1e-6);
    assert(abs(bounce_frame[3] - 0.3) < 1e-6);

    // Part C: pure +/- 0.005 noise with no armed crossing falls back to latest samples.
    var sb_pure_noise = kometa_dsp::ScopeBuffer { .. };
    kometa_dsp::scope_push_mono(sb_pure_noise, noise);
    var fallback_noise: f32[64] = [0.0; 64];
    assert(kometa_dsp::scope_capture_triggered(sb_pure_noise, fallback_noise));
    assert(abs(fallback_noise[0] - (-0.005)) < 1e-6);
    assert(abs(fallback_noise[1] - 0.005) < 1e-6);
    assert(abs(fallback_noise[63] - 0.005) < 1e-6);
}

fn test_silence_dc_and_validation() {
    var sb = kometa_dsp::ScopeBuffer { .. };
    var small_out: f32[64] = [0.0; 64];

    // Insufficient samples and invalid output lengths fail cleanly.
    assert(!kometa_dsp::scope_capture_triggered(sb, small_out));
    assert(!kometa_dsp::scope_capture_triggered(sb, small_out[..0]));

    var partial: f32[32] = [0.1; 32];
    kometa_dsp::scope_push_mono(sb, partial);
    assert(!kometa_dsp::scope_capture_triggered(sb, small_out));
    assert(kometa_dsp::scope_capture_triggered(sb, small_out[..32]));

    // Oversized capture (> 2048) rejected even when ring is full.
    var full_zeros: f32[4096] = [0.0; 4096];
    kometa_dsp::scope_push_mono(sb, full_zeros);
    var too_big: f32[2049] = [0.0; 2049];
    assert(!kometa_dsp::scope_capture_triggered(sb, too_big));
    assert(kometa_dsp::scope_capture_triggered(sb, too_big[..2048]));

    // Silence fallback returns true and fills zeros.
    var silence_out: f32[128] = [1.0; 128];
    assert(kometa_dsp::scope_capture_triggered(sb, silence_out));
    for s in silence_out {
        assert(s == 0.0);
    }

    // Positive DC fallback.
    var sb_pos = kometa_dsp::ScopeBuffer { .. };
    var pos_dc: f32[512] = [0.35; 512];
    kometa_dsp::scope_push_mono(sb_pos, pos_dc);
    var dc_out: f32[128] = [0.0; 128];
    assert(kometa_dsp::scope_capture_triggered(sb_pos, dc_out));
    for s in dc_out {
        assert(abs(s - 0.35) < 1e-6);
    }

    // Negative DC fallback.
    var sb_neg = kometa_dsp::ScopeBuffer { .. };
    var neg_dc: f32[512] = [-0.65; 512];
    kometa_dsp::scope_push_mono(sb_neg, neg_dc);
    assert(kometa_dsp::scope_capture_triggered(sb_neg, dc_out));
    for s in dc_out {
        assert(abs(s - (-0.65)) < 1e-6);
    }
}

fn test_stereo_downmix_and_ring_wrap() {
    var sb = kometa_dsp::ScopeBuffer { .. };
    // 9 floats = 4 stereo pairs + 1 trailing unpaired sample (ignored).
    let stereo: f32[9] = [0.8, -0.2, -1.0, -1.0, 0.5, 0.5, 1.0, 0.0, 0.25];
    kometa_dsp::scope_push_stereo_downmix(sb, stereo);
    assert(sb.filled == 4);
    assert(sb.write_pos == 4);

    var out4: f32[4] = [0.0; 4];
    assert(kometa_dsp::scope_capture_triggered(sb, out4));
    assert(abs(out4[0] - 0.3) < 1e-6);
    assert(abs(out4[1] - (-1.0)) < 1e-6);
    assert(abs(out4[2] - 0.5) < 1e-6);
    assert(abs(out4[3] - 0.5) < 1e-6);

    // Non-finite sanitization in stereo downmix and mono push.
    let nan_v = test_make_nan_f32();
    let pinf_v = test_make_inf_f32(true);
    let ninf_v = test_make_inf_f32(false);

    var sb_san = kometa_dsp::ScopeBuffer { .. };
    let bad_stereo: f32[6] = [nan_v, 0.6, pinf_v, -0.4, ninf_v, nan_v];
    kometa_dsp::scope_push_stereo_downmix(sb_san, bad_stereo);
    let bad_mono: f32[5] = [nan_v, pinf_v, ninf_v, 2.5, -3.5];
    kometa_dsp::scope_push_mono(sb_san, bad_mono);
    assert(sb_san.filled == 8);

    var out8: f32[8] = [0.0; 8];
    assert(kometa_dsp::scope_capture_triggered(sb_san, out8));
    for s in out8 {
        assert(kometa_dsp::dsp_is_finite_f32(s));
    }
    assert(abs(out8[0] - 0.3) < 1e-6);
    assert(abs(out8[1] - (-0.2)) < 1e-6);
    assert(out8[2] == 0.0);
    assert(out8[3] == 0.0);
    assert(out8[4] == 0.0);
    assert(out8[5] == 0.0);
    assert(out8[6] == 1.0);
    assert(out8[7] == -1.0);

    // Ring wraparound past 4096 samples preserves exact chronological tail.
    var sb_wrap = kometa_dsp::ScopeBuffer { .. };
    var chunk_buf: f32[250] = [0.0; 250];
    for b in 0..22 {
        for i in 0..250 {
            let idx = b * 250 + i;
            chunk_buf[i] = 0.1 + 0.8 * ((idx as f32) / 5500.0);
        }
        kometa_dsp::scope_push_mono(sb_wrap, chunk_buf);
    }
    // 22 * 250 = 5500 samples pushed (> 4096).
    assert(sb_wrap.filled == kometa_dsp::SCOPE_RING_CAP);
    assert(sb_wrap.write_pos == (5500 & 4095));

    var tail: f32[128] = [0.0; 128];
    assert(kometa_dsp::scope_capture_triggered(sb_wrap, tail));
    for i in 0..128 {
        let expected: f32 = 0.1 + 0.8 * (((5500 - 128 + i) as f32) / 5500.0);
        assert(abs(tail[i] - expected) < 1e-6);
    }
}

fn test_envelope_decimator() {
    // Reject non-positive bucket_samples.
    let bad0, ok0 = kometa_dsp::scope_envelope_init(0);
    assert(!ok0 && bad0.bucket_samples == 0);
    let bad1, ok1 = kometa_dsp::scope_envelope_init(-128);
    assert(!ok1 && bad1.bucket_samples == 0);

    // Exact quantization across boundary values and clamping.
    var env_q, ok_q = kometa_dsp::scope_envelope_init(4);
    assert(ok_q);
    let q_pcm: f32[20] = [
        -1.0, 0.0, 0.0, 1.0,
        0.0, 0.0, 0.0, 0.0,
        -0.5, 0.25, 0.5, 0.1,
        -2.5, 0.0, 3.0, 0.5,
        0.5, 0.5, 0.5, 0.5,
    ];
    var q_peaks: kometa_dsp::ScopePeakPair[8] = [kometa_dsp::ScopePeakPair { .. }; 8];
    let n_q = kometa_dsp::scope_envelope_feed(env_q, q_pcm, q_peaks);
    assert(n_q == 5);
    assert(q_peaks[0].min_q == -127 && q_peaks[0].max_q == 127);
    assert(q_peaks[1].min_q == 0 && q_peaks[1].max_q == 0);
    assert(q_peaks[2].min_q == -64 && q_peaks[2].max_q == 64);
    assert(q_peaks[3].min_q == -127 && q_peaks[3].max_q == 127);
    assert(q_peaks[4].min_q == 64 && q_peaks[4].max_q == 64);
    assert(env_q.cur_count == 0);

    // Flushing an empty accumulator returns false.
    let empty_tail, has_empty = kometa_dsp::scope_envelope_flush(env_q);
    assert(!has_empty);
    assert(empty_tail.min_q == 0 && empty_tail.max_q == 0);

    // Split feed across arbitrary chunk boundaries matches single-pass feed identically.
    var stream_pcm: f32[30] = [0.0; 30];
    for i in 0..30 {
        stream_pcm[i] = ((i - 15) as f32) / 15.0;
    }

    var env_full, ok_full = kometa_dsp::scope_envelope_init(10);
    assert(ok_full);
    var full_peaks: kometa_dsp::ScopePeakPair[4] = [kometa_dsp::ScopePeakPair { .. }; 4];
    let n_full = kometa_dsp::scope_envelope_feed(env_full, stream_pcm, full_peaks);
    assert(n_full == 3);

    var env_split, ok_split = kometa_dsp::scope_envelope_init(10);
    assert(ok_split);
    var split_peaks: kometa_dsp::ScopePeakPair[4] = [kometa_dsp::ScopePeakPair { .. }; 4];
    let splits:         i64[5] = [3, 7, 1, 14, 5];
    let expected_emits: i64[5] = [0, 1, 0, 1, 1];
    var offset:      i64 = 0;
    var total_split: i64 = 0;
    for s_idx in 0..splits.len {
        let len = splits[s_idx];
        let emitted = kometa_dsp::scope_envelope_feed(
            env_split,
            stream_pcm[offset..offset + len],
            split_peaks[total_split..],
        );
        assert(emitted == expected_emits[s_idx]);
        offset += len;
        total_split += emitted;
    }
    assert(total_split == 3);
    for i in 0..3 {
        assert(split_peaks[i].min_q == full_peaks[i].min_q);
        assert(split_peaks[i].max_q == full_peaks[i].max_q);
    }

    // out_peaks capacity clamping + partial tail flush.
    var env_cap, ok_cap = kometa_dsp::scope_envelope_init(4);
    assert(ok_cap);
    let cap_pcm: f32[22] = [
        -1.0, 0.0, 0.0, 0.5,
        -0.25, 0.25, 0.0, 0.0,
        -0.8, 0.8, 0.0, 0.0,
        0.1, 0.2, 0.3, 0.4,
        -0.4, -0.3, -0.2, -0.1,
        -0.5, 0.75,
    ];
    var small_peaks: kometa_dsp::ScopePeakPair[2] = [kometa_dsp::ScopePeakPair { .. }; 2];
    let n_clamped = kometa_dsp::scope_envelope_feed(env_cap, cap_pcm, small_peaks);
    assert(n_clamped == 2);
    assert(small_peaks[0].min_q == -127 && small_peaks[0].max_q == 64);
    assert(small_peaks[1].min_q == -32 && small_peaks[1].max_q == 32);
    assert(env_cap.cur_count == 2);

    // Flush emits the final 2-sample partial bucket [-0.5, 0.75] -> (-64, 95) and resets.
    let tail_pair, has_tail = kometa_dsp::scope_envelope_flush(env_cap);
    assert(has_tail);
    assert(tail_pair.min_q == -64);
    assert(tail_pair.max_q == 95);
    assert(env_cap.cur_count == 0);

    let after_flush, has_after = kometa_dsp::scope_envelope_flush(env_cap);
    assert(!has_after);
    assert(after_flush.min_q == 0 && after_flush.max_q == 0);

    // Zero-capacity output slice and empty input slice are safe no-ops.
    assert(kometa_dsp::scope_envelope_feed(env_cap, cap_pcm[..0], small_peaks) == 0);
    assert(kometa_dsp::scope_envelope_feed(env_cap, cap_pcm[..4], small_peaks[..0]) == 0);
    assert(env_cap.cur_count == 0);

    // NaN / +/-Inf sanitization inside envelope feed.
    let nan_v = test_make_nan_f32();
    let pinf_v = test_make_inf_f32(true);
    let ninf_v = test_make_inf_f32(false);

    var env_nan, ok_nan = kometa_dsp::scope_envelope_init(4);
    assert(ok_nan);
    let nan_pcm: f32[12] = [
        nan_v, pinf_v, ninf_v, 0.5,
        nan_v, -0.5, pinf_v, nan_v,
        nan_v, nan_v, nan_v, nan_v,
    ];
    var nan_peaks: kometa_dsp::ScopePeakPair[4] = [kometa_dsp::ScopePeakPair { .. }; 4];
    let n_nan = kometa_dsp::scope_envelope_feed(env_nan, nan_pcm, nan_peaks);
    assert(n_nan == 3);
    assert(nan_peaks[0].min_q == 0 && nan_peaks[0].max_q == 64);
    assert(nan_peaks[1].min_q == -64 && nan_peaks[1].max_q == 0);
    assert(nan_peaks[2].min_q == 0 && nan_peaks[2].max_q == 0);
}

fn main() {
    test_triggered_sine_phase_lock();
    test_hysteresis_rejects_noise_ripples();
    test_silence_dc_and_validation();
    test_stereo_downmix_and_ring_wrap();
    test_envelope_decimator();
    print("dsp scope tests ok\n");
}
