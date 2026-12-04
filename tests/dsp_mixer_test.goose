// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp mixer tests ok
import std;
import kometa_dsp from "..";

inline fn abs_f32(x: f32) -> f32 {
    return if x < 0.0 { -x } else { x };
}

inline fn abs_i64(x: i64) -> i64 {
    return if x < 0 { -x } else { x };
}

inline fn approx_eq_f32(a: f32, b: f32, tol: f32) -> bool {
    return abs_f32(a - b) <= tol;
}

fn test_gain_ramp_monotonic_and_snap() {
    var ramp = kometa_dsp::MixerGainRamp { current: 0.5, target: 0.5, step: 0.0, remaining_frames: 0 };

    // Snap immediately when ramp_frames == 0 or negative.
    kometa_dsp::mixer_ramp_set_target(ramp, 0.0, 0);
    assert(ramp.current == 0.0);
    assert(ramp.target == 0.0);
    assert(ramp.step == 0.0);
    assert(ramp.remaining_frames == 0);

    kometa_dsp::mixer_ramp_set_target(ramp, 0.75, -10);
    assert(ramp.current == 0.75);
    assert(ramp.target == 0.75);
    assert(ramp.remaining_frames == 0);

    // Non-finite target gain sanitizes to 0.0.
    var zero_f32: f32 = 0.0;
    var one_f32:  f32 = 1.0;
    let nan_val: f32 = zero_f32 / zero_f32;
    let pos_inf: f32 = one_f32 / zero_f32;
    kometa_dsp::mixer_ramp_set_target(ramp, nan_val, 0);
    assert(ramp.current == 0.0);
    assert(ramp.target == 0.0);
    kometa_dsp::mixer_ramp_set_target(ramp, pos_inf, 10);
    assert(ramp.target == 0.0);
    kometa_dsp::mixer_ramp_set_target(ramp, 0.0, 0);

    // Monotonic ramp from 0.0 to 1.0 over 100 stereo frames.
    kometa_dsp::mixer_ramp_set_target(ramp, 1.0, 100);
    assert(ramp.remaining_frames == 100);

    var src: f32[200] = [0.0; 200];
    for f in 0..100 {
        src[f * 2] = 1.0;
        src[f * 2 + 1] = -0.5;
    }

    var dst: f32[200] = [9.0; 200];
    kometa_dsp::mixer_clear(dst);
    for s in dst {
        assert(s == 0.0);
    }

    let mixed = kometa_dsp::mixer_accumulate_stereo(dst, src, ramp);
    assert(mixed == 100);
    assert(ramp.current == 1.0);
    assert(ramp.target == 1.0);
    assert(ramp.step == 0.0);
    assert(ramp.remaining_frames == 0);

    var prev: f32 = 0.0;
    for f in 0..100 {
        let l = dst[f * 2];
        let r = dst[f * 2 + 1];
        assert(l > prev);
        assert(l - prev <= 0.0105);
        assert(approx_eq_f32(r, -0.5 * l, 1e-5));
        prev = l;
    }
    assert(approx_eq_f32(dst[198], 1.0, 1e-6));
    assert(approx_eq_f32(dst[199], -0.5, 1e-6));

    // Downward ramp split across two chunks (20 frames + 30 frames = 50 frames).
    kometa_dsp::mixer_ramp_set_target(ramp, 0.25, 50);
    var dst_down: f32[100] = [0.0; 100];
    let m1 = kometa_dsp::mixer_accumulate_stereo(dst_down[0..40], src[0..40], ramp);
    assert(m1 == 20);
    assert(ramp.remaining_frames == 30);
    let m2 = kometa_dsp::mixer_accumulate_stereo(dst_down[40..100], src[40..100], ramp);
    assert(m2 == 30);
    assert(ramp.remaining_frames == 0);
    assert(ramp.current == 0.25);

    var prev_down: f32 = 1.0;
    for f in 0..50 {
        let l = dst_down[f * 2];
        assert(l < prev_down);
        assert(prev_down - l <= 0.0155);
        prev_down = l;
    }
    assert(approx_eq_f32(dst_down[98], 0.25, 1e-6));
}

fn test_multi_source_mix_and_clip_modes() {
    var zero_f32: f32 = 0.0;
    var one_f32:  f32 = 1.0;
    let nan_val: f32 = zero_f32 / zero_f32;
    let pos_inf: f32 = one_f32 / zero_f32;
    let neg_inf: f32 = -one_f32 / zero_f32;

    // 4 stereo frames = 8 samples.
    // Frame 0: hot positive/negative sum (2.0, -2.6)
    // Frame 1: in-range sum (0.5, -0.25)
    // Frame 2: src_b has NaN/Inf -> sanitized to 0.0, preserves src_a (0.4, -0.3)
    // Frame 3: saturated positive/negative (4.0, -4.0)
    var src_a: f32[8] = [0.6, -0.8, 0.2, -0.1, 0.4, -0.3, 2.0, -2.0];
    var src_b: f32[8] = [0.7, -0.9, 0.15, -0.075, nan_val, pos_inf, 1.0, -1.0];

    var ramp_a = kometa_dsp::MixerGainRamp { current: 1.0, target: 1.0, step: 0.0, remaining_frames: 0 };
    var ramp_b = kometa_dsp::MixerGainRamp { current: 2.0, target: 2.0, step: 0.0, remaining_frames: 0 };

    var bus_hard: f32[10] = [5.0; 10];
    var bus_soft: f32[10] = [5.0; 10];
    kometa_dsp::mixer_clear(bus_hard);
    kometa_dsp::mixer_clear(bus_soft);

    assert(kometa_dsp::mixer_accumulate_stereo(bus_hard, src_a, ramp_a) == 4);
    assert(kometa_dsp::mixer_accumulate_stereo(bus_hard, src_b, ramp_b) == 4);
    assert(kometa_dsp::mixer_accumulate_stereo(bus_soft, src_a, ramp_a) == 4);
    assert(kometa_dsp::mixer_accumulate_stereo(bus_soft, src_b, ramp_b) == 4);

    // Verify pre-clip accumulation accuracy and input NaN/Inf sanitization.
    assert(approx_eq_f32(bus_hard[0], 2.0, 1e-5));
    assert(approx_eq_f32(bus_hard[1], -2.6, 1e-5));
    assert(approx_eq_f32(bus_hard[2], 0.5, 1e-5));
    assert(approx_eq_f32(bus_hard[3], -0.25, 1e-5));
    assert(approx_eq_f32(bus_hard[4], 0.4, 1e-5));
    assert(approx_eq_f32(bus_hard[5], -0.3, 1e-5));
    assert(approx_eq_f32(bus_hard[6], 4.0, 1e-5));
    assert(approx_eq_f32(bus_hard[7], -4.0, 1e-5));

    // Inject non-finite bus values into frame 4 to verify finalize sanitization.
    bus_hard[8] = nan_val;
    bus_hard[9] = neg_inf;
    bus_soft[8] = nan_val;
    bus_soft[9] = pos_inf;

    kometa_dsp::mixer_finalize(bus_hard, kometa_dsp::MixerClipMode.HardClamp);
    assert(bus_hard[0] == 1.0);
    assert(bus_hard[1] == -1.0);
    assert(approx_eq_f32(bus_hard[2], 0.5, 1e-5));
    assert(approx_eq_f32(bus_hard[3], -0.25, 1e-5));
    assert(bus_hard[6] == 1.0);
    assert(bus_hard[7] == -1.0);
    assert(bus_hard[8] == 0.0);
    assert(bus_hard[9] == 0.0);

    kometa_dsp::mixer_finalize(bus_soft, kometa_dsp::MixerClipMode.SoftTanh);
    let expected_tanh_2 = kometa_dsp::dsp_tanh_f32(2.0);
    assert(expected_tanh_2 > 0.9 && expected_tanh_2 < 1.0);
    assert(approx_eq_f32(bus_soft[0], expected_tanh_2, 1e-6));
    assert(bus_soft[0] < 1.0);
    assert(bus_soft[1] > -1.0 && bus_soft[1] < -0.9);
    assert(bus_soft[2] > 0.0 && bus_soft[2] < bus_soft[0]);
    assert(bus_soft[6] == 1.0);
    assert(bus_soft[7] == -1.0);
    assert(bus_soft[8] == 0.0);
    assert(bus_soft[9] == 0.0);

    // Odd-length slice only mixes whole stereo frames and leaves trailing sample untouched.
    var odd_dst: f32[5] = [0.0, 0.0, 0.0, 0.0, 7.0];
    var odd_src: f32[5] = [0.25, -0.25, 0.5, -0.5, 99.0];
    assert(kometa_dsp::mixer_accumulate_stereo(odd_dst, odd_src, ramp_a) == 2);
    assert(approx_eq_f32(odd_dst[0], 0.25, 1e-6));
    assert(approx_eq_f32(odd_dst[3], -0.5, 1e-6));
    assert(odd_dst[4] == 7.0);
}

fn test_resampler_invalid_rates_and_reset() {
    let _, ok0 = kometa_dsp::resampler_init(0, 48000);
    assert(!ok0);
    let _, ok1 = kometa_dsp::resampler_init(48000, 0);
    assert(!ok1);
    let _, ok2 = kometa_dsp::resampler_init(4000, 48000);
    assert(!ok2);
    let _, ok3 = kometa_dsp::resampler_init(48000, 4000);
    assert(!ok3);
    let _, ok4 = kometa_dsp::resampler_init(384000, 48000);
    assert(!ok4);
    let _, ok5 = kometa_dsp::resampler_init(48000, 384000);
    assert(!ok5);
    let _, ok6 = kometa_dsp::resampler_init(7999, 48000);
    assert(!ok6);
    let _, ok7 = kometa_dsp::resampler_init(48000, 192001);
    assert(!ok7);

    var rs, ok_ok = kometa_dsp::resampler_init(8000, 192000);
    assert(ok_ok);
    assert(rs.in_rate == 8000);
    assert(rs.out_rate == 192000);

    var dummy_in:  f32[16]  = [0.5; 16];
    var dummy_out: f32[128] = [0.0; 128];
    let res = kometa_dsp::resampler_process_stereo(rs, dummy_in, dummy_out);
    assert(res.in_frames_consumed > 0);
    assert(rs.primed);

    kometa_dsp::resampler_reset(rs);
    assert(rs.in_rate == 8000);
    assert(rs.out_rate == 192000);
    assert(rs.frac_pos == 0.0);
    assert(!rs.primed);
    for i in 0..4 {
        assert(rs.hist_l[i] == 0.0);
        assert(rs.hist_r[i] == 0.0);
    }
}

fn test_resampler_unity_48k() {
    var rs, ok = kometa_dsp::resampler_init(48000, 48000);
    assert(ok);
    assert(rs.step_ratio == 1.0);

    var zero_f32: f32 = 0.0;
    let nan_val: f32 = zero_f32 / zero_f32;

    var in_pcm: f32[256] = [0.0; 256];
    for f in 0..128 {
        let phase = kometa_dsp::DSP_TAU * 1000.0 * (f as f64) / 48000.0;
        in_pcm[f * 2] = kometa_dsp::dsp_sin(phase) as f32;
        in_pcm[f * 2 + 1] = kometa_dsp::dsp_cos(phase) as f32;
    }
    in_pcm[20] = nan_val;

    var out_pcm: f32[256] = [0.0; 256];
    let res = kometa_dsp::resampler_process_stereo(rs, in_pcm, out_pcm);
    assert(res.in_frames_consumed == 128);
    assert(res.out_frames_written == 128);
    assert(out_pcm[20] == 0.0);

    for i in 0..256 {
        if i == 20 {
            continue;
        }
        assert(out_pcm[i] == in_pcm[i]);
    }
}

fn test_resampler_upsample_44100_to_48000() {
    var rs, ok = kometa_dsp::resampler_init(44100, 48000);
    assert(ok);

    var in_pcm: f32[882] = [0.0; 882];
    for n in 0..441 {
        let t = (n as f64) / 44100.0;
        in_pcm[n * 2] = kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
        in_pcm[n * 2 + 1] = kometa_dsp::dsp_cos(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
    }

    var out_pcm: f32[1024] = [0.0; 1024];
    let res = kometa_dsp::resampler_process_stereo(rs, in_pcm, out_pcm);
    assert(res.in_frames_consumed == 441);

    // floor(441 * 48000 / 44100) == 480; allow within 2 frames for 4-point lookahead.
    let expected_frames: i64 = (441 * 48000) / 44100;
    assert(abs_i64(res.out_frames_written - expected_frames) <= 2);

    // Check analytic 1000 Hz sine/cosine accuracy after initial 4-sample priming.
    for m in 4..res.out_frames_written {
        let t = (m as f64) / 48000.0;
        let exp_l = kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
        let exp_r = kometa_dsp::dsp_cos(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
        assert(abs_f32(out_pcm[m * 2] - exp_l) < 0.01);
        assert(abs_f32(out_pcm[m * 2 + 1] - exp_r) < 0.01);
    }
}

fn test_resampler_downsample_48000_to_44100() {
    var rs, ok = kometa_dsp::resampler_init(48000, 44100);
    assert(ok);

    var in_pcm: f32[960] = [0.0; 960];
    for n in 0..480 {
        let t = (n as f64) / 48000.0;
        in_pcm[n * 2] = kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
        in_pcm[n * 2 + 1] = kometa_dsp::dsp_cos(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
    }

    var out_pcm: f32[1024] = [0.0; 1024];
    let res = kometa_dsp::resampler_process_stereo(rs, in_pcm, out_pcm);
    assert(res.in_frames_consumed == 480);

    let expected_frames: i64 = (480 * 44100) / 48000;
    assert(abs_i64(res.out_frames_written - expected_frames) <= 2);

    for m in 4..res.out_frames_written {
        let t = (m as f64) / 44100.0;
        let exp_l = kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
        let exp_r = kometa_dsp::dsp_cos(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
        assert(abs_f32(out_pcm[m * 2] - exp_l) < 0.01);
        assert(abs_f32(out_pcm[m * 2 + 1] - exp_r) < 0.01);
    }
}

fn run_chunked_resample(
    in_pcm:          const f32[:],
    in_chunk_frames: i64,
    out_buf:         f32[:],
) -> i64 {
    var rs, ok = kometa_dsp::resampler_init(44100, 48000);
    assert(ok);

    let total_in_frames = in_pcm.len / 2;
    var in_off:  i64 = 0;
    var out_off: i64 = 0;

    while in_off < total_in_frames {
        let chunk_end = min(in_off + in_chunk_frames, total_in_frames);
        var pos = in_off;
        while pos < chunk_end {
            let res = kometa_dsp::resampler_process_stereo(
                rs,
                in_pcm[(pos * 2)..(chunk_end * 2)],
                out_buf[(out_off * 2)..out_buf.len],
            );
            assert(res.in_frames_consumed > 0 || res.out_frames_written > 0);
            pos += res.in_frames_consumed;
            out_off += res.out_frames_written;
        }
        in_off = chunk_end;
    }
    return out_off;
}

fn test_resampler_chunk_invariance() {
    var in_pcm: f32[882] = [0.0; 882];
    for n in 0..441 {
        let t = (n as f64) / 44100.0;
        let l = 0.6 * kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 440.0 * t)
            + 0.4 * kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1200.0 * t);
        let r = kometa_dsp::dsp_cos(kometa_dsp::DSP_TAU * 880.0 * t);
        in_pcm[n * 2] = l as f32;
        in_pcm[n * 2 + 1] = r as f32;
    }

    var out_bulk: f32[1024] = [0.0; 1024];
    var out_17:   f32[1024] = [0.0; 1024];
    var out_1:    f32[1024] = [0.0; 1024];

    let frames_bulk = run_chunked_resample(in_pcm, 441, out_bulk);
    let frames_17 = run_chunked_resample(in_pcm, 17, out_17);
    let frames_1 = run_chunked_resample(in_pcm, 1, out_1);

    assert(frames_bulk > 470);
    assert(frames_17 == frames_bulk);
    assert(frames_1 == frames_bulk);

    for i in 0..(frames_bulk * 2) {
        assert(abs_f32(out_bulk[i] - out_17[i]) < 1e-5);
        assert(abs_f32(out_bulk[i] - out_1[i]) < 1e-5);
    }

    // Small output buffer pull loop (13-frame output chunks) must also match identically.
    var rs_small, ok_small = kometa_dsp::resampler_init(44100, 48000);
    assert(ok_small);
    var out_small: f32[1024] = [0.0; 1024];
    var in_off:    i64       = 0;
    var out_off:   i64       = 0;
    while true {
        let in_start = in_off * 2;
        let out_start = out_off * 2;
        let out_end = min((out_off + 13) * 2, out_small.len);
        let res = kometa_dsp::resampler_process_stereo(
            rs_small,
            in_pcm[in_start..in_pcm.len],
            out_small[out_start..out_end],
        );
        in_off += res.in_frames_consumed;
        out_off += res.out_frames_written;
        if res.in_frames_consumed == 0 && res.out_frames_written == 0 {
            break;
        }
    }
    assert(in_off == 441);
    assert(out_off == frames_bulk);
    for i in 0..(frames_bulk * 2) {
        assert(abs_f32(out_bulk[i] - out_small[i]) < 1e-5);
    }
}

fn main() {
    test_gain_ramp_monotonic_and_snap();
    test_multi_source_mix_and_clip_modes();
    test_resampler_invalid_rates_and_reset();
    test_resampler_unity_48k();
    test_resampler_upsample_44100_to_48000();
    test_resampler_downsample_48000_to_44100();
    test_resampler_chunk_invariance();
    print("dsp mixer tests ok\n");
}
