// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp fft tests ok
import std;
import kometa_dsp from "..";

fn near_f32(a: f32, b: f32, eps: f32) -> bool {
    return abs(a - b) <= eps;
}

fn fill_sine(buf: f32[:], freq_hz: f64, sample_rate: f64, amp: f64) {
    for i in 0..buf.len {
        let phase: f64 = kometa_dsp::DSP_TAU * freq_hz * (i as f64) / sample_rate;
        buf[i] = (amp * kometa_dsp::dsp_sin(phase)) as f32;
    }
}

fn find_peak_index(xs: const f32[:]) -> i64 {
    var best_idx: i64 = 0;
    var best_val: f32 = xs[0];
    for i in 1..xs.len {
        if xs[i] > best_val {
            best_val = xs[i];
            best_idx = i;
        }
    }
    return best_idx;
}

fn test_plan_validation() {
    var plan = kometa_dsp::FftPlan {};
    var ws = kometa_dsp::FftWorkspace {};

    // Uninitialized plan must be rejected.
    var dummy_pcm: f32[64] = [0.0; 64];
    assert(!kometa_dsp::fft_execute_inplace(plan, ws.re, ws.im));
    let uninit_bins, uninit_ok = kometa_dsp::fft_analyze_pcm(plan, ws, dummy_pcm);
    assert(!uninit_ok && uninit_bins == 0);

    // Invalid FFT sizes rejected.
    const bad_sizes: i64[7] = [0, -64, 32, 63, 100, 1023, 4096];
    for sz in bad_sizes {
        assert(!kometa_dsp::fft_plan_init(plan, sz));
        assert(plan.size == 0);
        assert(plan.log2_size == 0);
    }

    // Valid power-of-two sizes accepted.
    const good_sizes: i64[6] = [64, 128, 256, 512, 1024, 2048];
    const good_log2:  i64[6] = [6, 7, 8, 9, 10, 11];
    for i in 0..good_sizes.len {
        let sz = good_sizes[i];
        assert(kometa_dsp::fft_plan_init(plan, sz));
        assert(plan.size == sz);
        assert(plan.log2_size == good_log2[i]);
        assert(near_f32(plan.hann[0], 0.0, 1e-5));
        assert(near_f32(plan.hann[sz - 1], 0.0, 1e-5));
        assert(plan.hann[sz / 2] > 0.99);
        assert(near_f32(plan.twiddle_re[0], 1.0, 1e-5));
        assert(near_f32(plan.twiddle_im[0], 0.0, 1e-5));
        assert(near_f32(plan.twiddle_re[sz / 4], 0.0, 1e-5));
        assert(near_f32(plan.twiddle_im[sz / 4], -1.0, 1e-5));
    }

    // Reject slices shorter than plan.size.
    assert(kometa_dsp::fft_plan_init(plan, 256));
    var short_re: f32[128] = [0.0; 128];
    var short_im: f32[128] = [0.0; 128];
    assert(!kometa_dsp::fft_execute_inplace(plan, short_re, short_im));
}

fn test_exact_dft_64() {
    var plan = kometa_dsp::FftPlan {};
    assert(kometa_dsp::fft_plan_init(plan, 64));

    var re: f32[64] = [0.0; 64];
    var im: f32[64] = [0.0; 64];

    // 1. Unit impulse [1, 0, 0, ...] -> flat re=1, im=0 across all 64 bins.
    re[0] = 1.0;
    assert(kometa_dsp::fft_execute_inplace(plan, re, im));
    for k in 0..64 {
        assert(near_f32(re[k], 1.0, 1e-5));
        assert(near_f32(im[k], 0.0, 1e-5));
    }

    // 2. DC [1, 1, ..., 1] -> re[0]=64, all other bins ~0.
    for i in 0..64 {
        re[i] = 1.0;
        im[i] = 0.0;
    }
    assert(kometa_dsp::fft_execute_inplace(plan, re, im));
    assert(near_f32(re[0], 64.0, 1e-4));
    assert(near_f32(im[0], 0.0, 1e-4));
    for k in 1..64 {
        assert(near_f32(re[k], 0.0, 1e-4));
        assert(near_f32(im[k], 0.0, 1e-4));
    }

    // 3. Pure cosine at bin k=7 -> peaks at bins 7 and 57 with amplitude 32.0, others < 1e-4.
    for i in 0..64 {
        let angle: f64 = kometa_dsp::DSP_TAU * 7.0 * (i as f64) / 64.0;
        re[i] = kometa_dsp::dsp_cos(angle) as f32;
        im[i] = 0.0;
    }
    assert(kometa_dsp::fft_execute_inplace(plan, re, im));
    for k in 0..64 {
        let expected_re: f32 = if k == 7 || k == 57 { 32.0 } else { 0.0 };
        assert(near_f32(re[k], expected_re, 1e-4));
        assert(near_f32(im[k], 0.0, 1e-4));
    }

    // 4. Pure sine at bin k=5 -> im[5] = -32.0, im[59] = +32.0, others < 1e-4.
    for i in 0..64 {
        let angle: f64 = kometa_dsp::DSP_TAU * 5.0 * (i as f64) / 64.0;
        re[i] = kometa_dsp::dsp_sin(angle) as f32;
        im[i] = 0.0;
    }
    assert(kometa_dsp::fft_execute_inplace(plan, re, im));
    for k in 0..64 {
        let expected_im: f32 = if k == 5 {
            -32.0
        } else if k == 59 {
            32.0
        } else {
            0.0
        };
        assert(near_f32(re[k], 0.0, 1e-4));
        assert(near_f32(im[k], expected_im, 1e-4));
    }
}

fn test_analyze_pcm_1khz() {
    var plan = kometa_dsp::FftPlan {};
    var ws = kometa_dsp::FftWorkspace {};
    assert(kometa_dsp::fft_plan_init(plan, 1024));

    var pcm: f32[1024] = [0.0; 1024];
    fill_sine(pcm, 1000.0, 48000.0, 1.0);

    let bins, ok = kometa_dsp::fft_analyze_pcm(plan, ws, pcm);
    assert(ok);
    assert(bins == 513);

    let peak_bin = find_peak_index(ws.mag_db[0..bins]);
    assert(peak_bin == 21);
    assert(ws.mag_db[21] > -1.5 && ws.mag_db[21] <= 0.0);

    for k in 0..10 {
        assert(ws.mag_db[k] < -45.0);
    }
    for k in 40..bins {
        assert(ws.mag_db[k] < -45.0);
    }

    // Short PCM slice should zero-pad safely and stay within [-100.0, 0.0].
    let short_bins, short_ok = kometa_dsp::fft_analyze_pcm(plan, ws, pcm[0..256], 0.0);
    assert(short_ok && short_bins == 513);
    for k in 0..short_bins {
        let v = ws.mag_db[k];
        assert(kometa_dsp::dsp_is_finite_f32(v));
        assert(v >= -100.0 && v <= 0.0);
    }
}

fn test_temporal_smoothing() {
    var plan = kometa_dsp::FftPlan {};
    var ws = kometa_dsp::FftWorkspace {};
    assert(kometa_dsp::fft_plan_init(plan, 1024));

    var sine_pcm: f32[1024] = [0.0; 1024];
    var silence:  f32[1024] = [0.0; 1024];
    fill_sine(sine_pcm, 1000.0, 48000.0, 1.0);

    let bins0, ok0 = kometa_dsp::fft_analyze_pcm(plan, ws, sine_pcm, 0.0);
    assert(ok0 && bins0 == 513);
    let db0: f32 = ws.mag_db[21];
    assert(db0 > -1.5 && db0 <= 0.0);

    let floor_db: f32 = -100.0;

    let bins1, ok1 = kometa_dsp::fft_analyze_pcm(plan, ws, silence, 0.8);
    assert(ok1 && bins1 == 513);
    let db1:  f32 = ws.mag_db[21];
    let exp1: f32 = 0.8 * db0 + 0.2 * floor_db;
    assert(near_f32(db1, exp1, 0.2));
    assert(db1 < db0 && db1 > -30.0);

    let bins2, ok2 = kometa_dsp::fft_analyze_pcm(plan, ws, silence, 0.8);
    assert(ok2 && bins2 == 513);
    let db2:  f32 = ws.mag_db[21];
    let exp2: f32 = 0.8 * db1 + 0.2 * floor_db;
    assert(near_f32(db2, exp2, 0.2));
    assert(db2 < db1);

    var prev = db2;
    for _ in 0..40 {
        let _, step_ok = kometa_dsp::fft_analyze_pcm(plan, ws, silence, 0.8);
        assert(step_ok);
        let cur = ws.mag_db[21];
        assert(cur <= prev + 1e-5);
        assert(cur >= -100.0);
        prev = cur;
    }
    assert(prev < -99.0);
}

fn test_log_bands() {
    var plan = kometa_dsp::FftPlan {};
    var ws = kometa_dsp::FftWorkspace {};
    assert(kometa_dsp::fft_plan_init(plan, 1024));

    var pcm:   f32[1024] = [0.0; 1024];
    var bands: f32[32]   = [0.0; 32];

    // 100 Hz bass sine lights up low bars, keeps high bars quiet.
    fill_sine(pcm, 100.0, 48000.0, 1.0);
    let bass_bins, bass_ok = kometa_dsp::fft_analyze_pcm(plan, ws, pcm, 0.0);
    assert(bass_ok && bass_bins == 513);
    assert(kometa_dsp::fft_bin_log_bands(ws.mag_db[0..bass_bins], 48000.0, 20.0, 20000.0, bands));

    for b in 0..32 {
        assert(kometa_dsp::dsp_is_finite_f32(bands[b]));
        assert(bands[b] >= 0.0 && bands[b] <= 1.0);
    }
    let bass_peak = find_peak_index(bands);
    assert(bass_peak >= 5 && bass_peak <= 10);
    assert(bands[bass_peak] > 0.85);
    for b in 20..32 {
        assert(bands[b] < 0.2);
    }

    // 8000 Hz treble sine lights up high bars, keeps low bars quiet.
    fill_sine(pcm, 8000.0, 48000.0, 1.0);
    let treble_bins, treble_ok = kometa_dsp::fft_analyze_pcm(plan, ws, pcm, 0.0);
    assert(treble_ok && treble_bins == 513);
    assert(kometa_dsp::fft_bin_log_bands(ws.mag_db[0..treble_bins], 48000.0, 20.0, 20000.0, bands));

    for b in 0..32 {
        assert(kometa_dsp::dsp_is_finite_f32(bands[b]));
        assert(bands[b] >= 0.0 && bands[b] <= 1.0);
    }
    let treble_peak = find_peak_index(bands);
    assert(treble_peak >= 24 && treble_peak <= 30);
    assert(bands[treble_peak] > 0.85);
    for b in 0..12 {
        assert(bands[b] < 0.2);
    }

    // Invalid parameter checks.
    assert(!kometa_dsp::fft_bin_log_bands(ws.mag_db[0..1], 48000.0, 20.0, 20000.0, bands));
    assert(!kometa_dsp::fft_bin_log_bands(ws.mag_db[0..treble_bins], 0.0, 20.0, 20000.0, bands));
    assert(!kometa_dsp::fft_bin_log_bands(ws.mag_db[0..treble_bins], 48000.0, 0.0, 20000.0, bands));
    assert(!kometa_dsp::fft_bin_log_bands(ws.mag_db[0..treble_bins], 48000.0, 500.0, 500.0, bands));
    assert(!kometa_dsp::fft_bin_log_bands(ws.mag_db[0..treble_bins], 48000.0, 20.0, 20000.0, bands[0..0]));
}

fn test_nan_sanitization() {
    var plan = kometa_dsp::FftPlan {};
    var ws = kometa_dsp::FftWorkspace {};
    assert(kometa_dsp::fft_plan_init(plan, 256));

    var zero: f32 = 0.0;
    var one:  f32 = 1.0;
    let nan_val:     f32 = zero / zero;
    let pos_inf_val: f32 = one / zero;
    let neg_inf_val: f32 = -one / zero;

    // 1. All-NaN input produces clean -100 dB floor with zero NaNs.
    var bad_pcm: f32[256] = [0.0; 256];
    for i in 0..256 {
        bad_pcm[i] = nan_val;
    }
    let bins0, ok0 = kometa_dsp::fft_analyze_pcm(plan, ws, bad_pcm, nan_val);
    assert(ok0 && bins0 == 129);
    for i in 0..256 {
        assert(kometa_dsp::dsp_is_finite_f32(ws.re[i]));
        assert(kometa_dsp::dsp_is_finite_f32(ws.im[i]));
    }
    for k in 0..bins0 {
        assert(kometa_dsp::dsp_is_finite_f32(ws.mag_db[k]));
        assert(near_f32(ws.mag_db[k], -100.0, 1e-4));
    }

    // 2. Mixed finite + NaN + +/-Inf input stays finite and bounded.
    fill_sine(bad_pcm, 1500.0, 48000.0, 0.8);
    bad_pcm[0] = nan_val;
    bad_pcm[17] = pos_inf_val;
    bad_pcm[99] = neg_inf_val;
    bad_pcm[200] = nan_val;
    let bins1, ok1 = kometa_dsp::fft_analyze_pcm(plan, ws, bad_pcm, 0.5);
    assert(ok1 && bins1 == 129);
    for k in 0..bins1 {
        let v = ws.mag_db[k];
        assert(kometa_dsp::dsp_is_finite_f32(v));
        assert(v >= -100.0 && v <= 0.0);
    }

    // 3. Log bands sanitize NaN entries inside mag_db.
    ws.mag_db[5] = nan_val;
    ws.mag_db[20] = pos_inf_val;
    var bands: f32[16] = [0.0; 16];
    assert(kometa_dsp::fft_bin_log_bands(ws.mag_db[0..bins1], 48000.0, 20.0, 20000.0, bands));
    for b in 0..16 {
        assert(kometa_dsp::dsp_is_finite_f32(bands[b]));
        assert(bands[b] >= 0.0 && bands[b] <= 1.0);
    }
}

fn main() {
    test_plan_validation();
    test_exact_dft_64();
    test_analyze_pcm_1khz();
    test_temporal_smoothing();
    test_log_bands();
    test_nan_sanitization();
    print("dsp fft tests ok\n");
}
