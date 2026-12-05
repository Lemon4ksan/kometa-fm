// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp webaudio tests ok
import std;
import kometa_dsp from "..";

inline fn abs_f64(x: f64) -> f64 {
    return if x < 0.0 { -x } else { x };
}

inline fn abs_f32(x: f32) -> f32 {
    return if x < 0.0 { -x } else { x };
}

inline fn approx_eq_f64(a: f64, b: f64, tol: f64) -> bool {
    return abs_f64(a - b) <= tol;
}

inline fn approx_eq_f32(a: f32, b: f32, tol: f32) -> bool {
    return abs_f32(a - b) <= tol;
}

fn fill_sine(buf: f32[:], freq_hz: f64, sample_rate: f64, amp: f64) {
    for i in 0..buf.len {
        let phase: f64 = kometa_dsp::DSP_TAU * freq_hz * i / sample_rate;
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

// Measures steady-state linear magnitude, real projection (`|H|*cos(phi)`), and imaginary
// projection (`|H|*sin(phi)`) of a biquad driven by a unit cosine wave through `process_mono`.
fn measure_steady_response(c: const kometa_dsp::BiquadCoeffs&, sample_rate: f64, freq_hz: f64) -> f64, f64, f64 {
    var st = kometa_dsp::BiquadState { .. };
    var buf: f32[480] = [0.0; 480];
    let w = kometa_dsp::DSP_TAU * freq_hz / sample_rate;
    var sample_idx: i64 = 0;

    // Warmup: 12 blocks = 5760 samples.
    for _ in 0..12 {
        for i in 0..480 {
            buf[i] = kometa_dsp::dsp_cos(sample_idx * w) as f32;
            sample_idx += 1;
        }
        c.process_mono(st, buf);
    }

    // Projection window: 10 blocks = 4800 samples (exact integer cycles for multiples of 10 Hz at 48 kHz).
    var sum_cos: f64 = 0.0;
    var sum_sin: f64 = 0.0;
    for _ in 0..10 {
        for i in 0..480 {
            buf[i] = kometa_dsp::dsp_cos(sample_idx * w) as f32;
            sample_idx += 1;
        }
        c.process_mono(st, buf);
        let base_idx = sample_idx - 480;
        for i in 0..480 {
            let phase = (base_idx + i) * w;
            let y: f64 = buf[i];
            sum_cos += y * kometa_dsp::dsp_cos(phase);
            sum_sin += y * kometa_dsp::dsp_sin(phase);
        }
    }

    // For y[n] = |H| * cos(n*w + phi) = |H| * (cos(phi)*cos(n*w) - sin(phi)*sin(n*w)):
    let re = 2.0 * sum_cos / 4800.0;
    let im = -2.0 * sum_sin / 4800.0;
    let mag = kometa_dsp::dsp_sqrt(re * re + im * im);
    return mag, re, im;
}

fn test_biquad_frequency_response() {
    var zero: f64 = 0.0;
    let nan_val: f64 = zero / zero;
    let inf_val: f64 = 1.0 / zero;

    // 1. Invalid inputs return (0.0, 0.0).
    let id = kometa_dsp::BiquadCoeffs { .. };
    let m_bad0, p_bad0 = id.frequency_response(0.0, 1000.0);
    assert(m_bad0 == 0.0 && p_bad0 == 0.0);
    let m_bad1, p_bad1 = id.frequency_response(48000.0, -1.0);
    assert(m_bad1 == 0.0 && p_bad1 == 0.0);
    let m_bad2, p_bad2 = id.frequency_response(48000.0, 24001.0);
    assert(m_bad2 == 0.0 && p_bad2 == 0.0);
    let m_bad3, p_bad3 = id.frequency_response(48000.0, nan_val);
    assert(m_bad3 == 0.0 && p_bad3 == 0.0);
    let m_bad4, p_bad4 = id.frequency_response(inf_val, 1000.0);
    assert(m_bad4 == 0.0 && p_bad4 == 0.0);

    let bad_c = kometa_dsp::BiquadCoeffs { b0: nan_val, .. };
    let m_bad5, p_bad5 = bad_c.frequency_response(48000.0, 1000.0);
    assert(m_bad5 == 0.0 && p_bad5 == 0.0);

    // 2. Identity passthrough: mag = 1.0, phase = 0.0 across DC .. Nyquist.
    const freqs: f64[5] = [0.0, 100.0, 1000.0, 12000.0, 24000.0];
    for f in freqs {
        let m, p = id.frequency_response(48000.0, f);
        assert(approx_eq_f64(m, 1.0, 1e-12));
        assert(approx_eq_f64(p, 0.0, 1e-12));
    }

    // 3. Inverting gain (b0 = -1): mag = 1.0, phase = PI.
    let inv = kometa_dsp::BiquadCoeffs { b0: -1.0, .. };
    let m_inv, p_inv = inv.frequency_response(48000.0, 1000.0);
    assert(approx_eq_f64(m_inv, 1.0, 1e-12));
    assert(approx_eq_f64(p_inv, kometa_dsp::DSP_PI, 1e-12));

    // 4. Pure 1-sample delay H(z) = z^-1: mag = 1.0, phase = -2*pi*f/fs (PI at Nyquist).
    let delay = kometa_dsp::BiquadCoeffs { b0: 0.0, b1: 1.0, b2: 0.0, a1: 0.0, a2: 0.0 };
    let m_d0, p_d0 = delay.frequency_response(48000.0, 0.0);
    assert(approx_eq_f64(m_d0, 1.0, 1e-12) && approx_eq_f64(p_d0, 0.0, 1e-12));
    let m_d1, p_d1 = delay.frequency_response(48000.0, 6000.0); // w = pi/4
    assert(approx_eq_f64(m_d1, 1.0, 1e-7));
    assert(approx_eq_f64(p_d1, -0.25 * kometa_dsp::DSP_PI, 1e-7));
    let m_d2, p_d2 = delay.frequency_response(48000.0, 12000.0); // w = pi/2
    assert(approx_eq_f64(m_d2, 1.0, 1e-7));
    assert(approx_eq_f64(p_d2, -kometa_dsp::DSP_HALF_PI, 1e-7));
    let m_d3, p_d3 = delay.frequency_response(48000.0, 18000.0); // w = 3*pi/4
    assert(approx_eq_f64(m_d3, 1.0, 1e-7));
    assert(approx_eq_f64(p_d3, -0.75 * kometa_dsp::DSP_PI, 1e-7));
    let m_d4, p_d4 = delay.frequency_response(48000.0, 24000.0); // w = pi
    assert(approx_eq_f64(m_d4, 1.0, 1e-7));
    assert(approx_eq_f64(abs_f64(p_d4), kometa_dsp::DSP_PI, 1e-7));

    // 5. Butterworth Lowpass at 1000 Hz, fs = 48000 Hz.
    let fs:   f64 = 48000.0;
    let q_bw: f64 = 0.7071067811865475;
    let lp, ok_lp = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Lowpass, fs, 1000.0, q_bw);
    assert(ok_lp);

    let m_lp_dc, p_lp_dc = lp.frequency_response(fs, 0.0);
    assert(approx_eq_f64(m_lp_dc, 1.0, 1e-10));
    assert(approx_eq_f64(p_lp_dc, 0.0, 1e-10));

    let m_lp_fc, p_lp_fc = lp.frequency_response(fs, 1000.0);
    assert(approx_eq_f64(m_lp_fc, kometa_dsp::DSP_INV_SQRT2, 1e-5));
    assert(approx_eq_f64(p_lp_fc, -kometa_dsp::DSP_HALF_PI, 1e-4));

    let m_lp_nyq, p_lp_nyq = lp.frequency_response(fs, 24000.0);
    assert(m_lp_nyq < 1e-12);
    assert(p_lp_nyq == 0.0);

    // Cross-check magnitude_db vs 20*log10(frequency_response.mag) across frequencies.
    const test_freqs: f64[5] = [20.0, 250.0, 1000.0, 4000.0, 12000.0];
    for f in test_freqs {
        let mag, _ = lp.frequency_response(fs, f);
        let db = lp.magnitude_db(fs, f);
        assert(approx_eq_f64(kometa_dsp::dsp_lin_to_db(mag), db, 1e-9));
    }

    // Verify time-domain process_mono amplitude and phase match frequency_response.
    const td_freqs: f64[3] = [250.0, 1000.0, 4000.0];
    for f in td_freqs {
        let exp_mag, exp_phase = lp.frequency_response(fs, f);
        let td_mag, td_re, td_im = measure_steady_response(lp, fs, f);
        assert(approx_eq_f64(td_mag, exp_mag, 5e-4));
        assert(approx_eq_f64(td_re, exp_mag * kometa_dsp::dsp_cos(exp_phase), 5e-4));
        assert(approx_eq_f64(td_im, exp_mag * kometa_dsp::dsp_sin(exp_phase), 5e-4));
    }

    // 6. Butterworth Highpass at 1000 Hz: DC = 0, fc = 1/sqrt(2) at +PI/2, Nyquist = 1.0 at 0.
    let hp, ok_hp = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Highpass, fs, 1000.0, q_bw);
    assert(ok_hp);
    let m_hp_dc, p_hp_dc = hp.frequency_response(fs, 0.0);
    assert(m_hp_dc == 0.0 && p_hp_dc == 0.0);
    let m_hp_fc, p_hp_fc = hp.frequency_response(fs, 1000.0);
    assert(approx_eq_f64(m_hp_fc, kometa_dsp::DSP_INV_SQRT2, 1e-5));
    assert(approx_eq_f64(p_hp_fc, kometa_dsp::DSP_HALF_PI, 1e-4));
    let m_hp_nyq, p_hp_nyq = hp.frequency_response(fs, 24000.0);
    assert(approx_eq_f64(m_hp_nyq, 1.0, 1e-10));
    assert(approx_eq_f64(p_hp_nyq, 0.0, 1e-10));

    // 7. Allpass at 1000 Hz: flat mag = 1.0, phase 0 at DC, +/-PI at fc, 0 at Nyquist.
    let ap, ok_ap = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Allpass, fs, 1000.0, q_bw);
    assert(ok_ap);
    let m_ap_dc, p_ap_dc = ap.frequency_response(fs, 0.0);
    assert(approx_eq_f64(m_ap_dc, 1.0, 1e-10) && approx_eq_f64(p_ap_dc, 0.0, 1e-10));
    let m_ap_fc, p_ap_fc = ap.frequency_response(fs, 1000.0);
    assert(approx_eq_f64(m_ap_fc, 1.0, 1e-10) && approx_eq_f64(abs_f64(p_ap_fc), kometa_dsp::DSP_PI, 1e-5));
    let m_ap_lo, p_ap_lo = ap.frequency_response(fs, 400.0);
    assert(approx_eq_f64(m_ap_lo, 1.0, 1e-10) && p_ap_lo < 0.0 && p_ap_lo > -kometa_dsp::DSP_PI);
    let m_ap_hi, p_ap_hi = ap.frequency_response(fs, 4000.0);
    assert(approx_eq_f64(m_ap_hi, 1.0, 1e-10) && p_ap_hi > 0.0 && p_ap_hi < kometa_dsp::DSP_PI);
    let m_ap_nyq, p_ap_nyq = ap.frequency_response(fs, 24000.0);
    assert(approx_eq_f64(m_ap_nyq, 1.0, 1e-10) && approx_eq_f64(p_ap_nyq, 0.0, 1e-10));

    // 8. Peaking (+6 dB at 1000 Hz) and Notch (null at 1000 Hz).
    let pk, ok_pk = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Peaking, fs, 1000.0, 1.0, 6.0);
    assert(ok_pk);
    let m_pk_fc, p_pk_fc = pk.frequency_response(fs, 1000.0);
    assert(approx_eq_f64(m_pk_fc, kometa_dsp::dsp_db_to_lin(6.0), 1e-5));
    assert(approx_eq_f64(p_pk_fc, 0.0, 1e-5));

    let notch, ok_n = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Notch, fs, 1000.0, 4.0);
    assert(ok_n);
    let m_n_fc, _ = notch.frequency_response(fs, 1000.0);
    assert(m_n_fc < 1e-5);
    let m_n_lo, _ = notch.frequency_response(fs, 100.0);
    assert(approx_eq_f64(m_n_lo, 1.0, 1e-2));
}

fn test_fft_blackman_and_byte_helpers() {
    var plan = kometa_dsp::FftPlan {};
    var ws = kometa_dsp::FftWorkspace {};

    // Initialize with Web Audio Blackman window at 2048.
    assert(plan.init(2048, kometa_dsp::FftWindowKind.Blackman));
    assert(plan.size == 2048);
    assert(plan.log2_size == 11);
    assert(plan.window_kind == kometa_dsp::FftWindowKind.Blackman);

    // Hann remains populated alongside Web Audio Blackman.
    assert(approx_eq_f32(plan.hann[0], 0.0, 1e-5));
    assert(plan.hann[1024] > 0.99);

    // Web Audio Blackman properties: w[0] == 0, w[N/4] == 0.34, w[N/2] == 1.0, w[1] == w[N-1].
    assert(approx_eq_f32(plan.blackman[0], 0.0, 1e-5));
    assert(approx_eq_f32(plan.blackman[512], 0.34, 1e-5));
    assert(approx_eq_f32(plan.blackman[1024], 1.0, 1e-5));
    assert(approx_eq_f32(plan.blackman[1], plan.blackman[2047], 1e-5));

    // Full-scale sine at 1000 Hz under Blackman window peaks around 0 dBFS.
    assert(plan.init(1024, kometa_dsp::FftWindowKind.Blackman));
    var pcm: f32[1024] = [0.0; 1024];
    fill_sine(pcm, 1000.0, 48000.0, 1.0);
    let bins, ok = plan.analyze_pcm(ws, pcm, 0.0);
    assert(ok && bins == 513);
    let peak_bin = find_peak_index(ws.mag_db[0..bins]);
    assert(peak_bin == 21);
    assert(ws.mag_db[21] > -1.5 && ws.mag_db[21] <= 0.0);

    // Blackman sidelobes far from peak drop deeper than -55 dBFS.
    for k in 0..10 {
        assert(ws.mag_db[k] < -55.0);
    }
    for k in 40..bins {
        assert(ws.mag_db[k] < -55.0);
    }

    // Quiet -40 dBFS sine (amp = 0.01) maps cleanly inside Web Audio [-100, -30] byte range.
    fill_sine(pcm, 1000.0, 48000.0, 0.01);
    let q_bins, q_ok = plan.analyze_pcm(ws, pcm, 0.0);
    assert(q_ok && q_bins == 513);
    assert(ws.mag_db[21] > -42.0 && ws.mag_db[21] < -38.0);

    var freq_bytes: u8[512] = [0; 512];
    assert(kometa_dsp::fft_byte_frequency_data(ws.mag_db[0..q_bins], -100.0, -30.0, freq_bytes));
    // Expected: floor((-40 - (-100)) / 70 * 255) ~= 218.
    assert(freq_bytes[21] >= 210 && freq_bytes[21] <= 225);
    assert(freq_bytes[0] == 0);
    assert(freq_bytes[511] == 0);

    // Direct boundary & clamping checks on fft_byte_frequency_data.
    var zero_f32: f32 = 0.0;
    var one_f32:  f32 = 1.0;
    let nan_f32:     f32 = zero_f32 / zero_f32;
    let pos_inf_f32: f32 = one_f32 / zero_f32;
    let neg_inf_f32: f32 = -one_f32 / zero_f32;

    var edge_db:    f32[8] = [-120.0, -100.0, -65.0, -30.0, 0.0, nan_f32, neg_inf_f32, pos_inf_f32];
    var edge_bytes: u8[10] = [77; 10];
    assert(kometa_dsp::fft_byte_frequency_data(edge_db, -100.0, -30.0, edge_bytes));
    assert(edge_bytes[0] == 0);
    assert(edge_bytes[1] == 0);
    assert(edge_bytes[2] == 127); // floor(0.5 * 255)
    assert(edge_bytes[3] == 255);
    assert(edge_bytes[4] == 255);
    assert(edge_bytes[5] == 0);
    assert(edge_bytes[6] == 0);
    assert(edge_bytes[7] == 255);
    // Trailing bytes beyond mag_db.len remain untouched.
    assert(edge_bytes[8] == 77 && edge_bytes[9] == 77);

    // Invalid min_db / max_db / empty slices rejected.
    assert(!kometa_dsp::fft_byte_frequency_data(edge_db, -30.0, -30.0, edge_bytes));
    assert(!kometa_dsp::fft_byte_frequency_data(edge_db, -20.0, -30.0, edge_bytes));
    assert(!kometa_dsp::fft_byte_frequency_data(edge_db, nan_f32, -30.0, edge_bytes));
    assert(!kometa_dsp::fft_byte_frequency_data(edge_db[0..0], -100.0, -30.0, edge_bytes));
    assert(!kometa_dsp::fft_byte_frequency_data(edge_db, -100.0, -30.0, edge_bytes[0..0]));

    // Time-domain byte conversion checks.
    var td_pcm:   f32[10] = [-1.5, -1.0, -0.5, 0.0, 0.5, 0.99, 1.0, 1.5, nan_f32, pos_inf_f32];
    var td_bytes: u8[12]  = [0; 12];
    assert(kometa_dsp::fft_byte_time_domain_data(td_pcm, td_bytes));
    assert(td_bytes[0] == 0);
    assert(td_bytes[1] == 0);
    assert(td_bytes[2] == 64);
    assert(td_bytes[3] == 128);
    assert(td_bytes[4] == 192);
    assert(td_bytes[5] == 254);
    assert(td_bytes[6] == 255);
    assert(td_bytes[7] == 255);
    assert(td_bytes[8] == 128);
    assert(td_bytes[9] == 128);
    // Zero-padded tail mapped to 128.
    assert(td_bytes[10] == 128 && td_bytes[11] == 128);

    assert(!kometa_dsp::fft_byte_time_domain_data(td_pcm[0..0], td_bytes));
    assert(!kometa_dsp::fft_byte_time_domain_data(td_pcm, td_bytes[0..0]));
}

fn test_mixer_planar_and_resample_to_planar() {
    var zero_f32: f32 = 0.0;
    let nan_f32: f32 = zero_f32 / zero_f32;
    let inf_f32: f32 = 1.0 / zero_f32;

    var left:  f32[8] = [9.0; 8];
    var right: f32[8] = [9.0; 8];

    // 1. Invalid channel counts / empty targets.
    var stereo_in: f32[9] = [0.1, -0.1, 0.2, -0.2, nan_f32, 0.3, inf_f32, -0.4, 99.0];
    assert(kometa_dsp::dsp_interleaved_to_planar_f32(stereo_in, 0, left, right) == 0);
    assert(kometa_dsp::dsp_interleaved_to_planar_f32(stereo_in, -1, left, right) == 0);
    assert(kometa_dsp::dsp_interleaved_to_planar_f32(stereo_in, 2, left[0..0], right) == 0);

    // 2. Stereo (channels = 2): ignores trailing odd sample and sanitizes NaN/Inf.
    let n_st = kometa_dsp::dsp_interleaved_to_planar_f32(stereo_in, 2, left, right);
    assert(n_st == 4);
    assert(approx_eq_f32(left[0], 0.1, 1e-6) && approx_eq_f32(right[0], -0.1, 1e-6));
    assert(approx_eq_f32(left[1], 0.2, 1e-6) && approx_eq_f32(right[1], -0.2, 1e-6));
    assert(left[2] == 0.0 && approx_eq_f32(right[2], 0.3, 1e-6));
    assert(left[3] == 0.0 && approx_eq_f32(right[3], -0.4, 1e-6));

    // 3. Mono (channels = 1): mirrors to right when non-empty, or fills left-only when right empty.
    var mono_in: f32[4] = [0.25, -0.5, nan_f32, 0.75];
    let n_m2 = kometa_dsp::dsp_interleaved_to_planar_f32(mono_in, 1, left, right);
    assert(n_m2 == 4);
    for i in 0..4 {
        assert(left[i] == right[i]);
    }
    assert(approx_eq_f32(left[0], 0.25, 1e-6) && left[2] == 0.0 && approx_eq_f32(left[3], 0.75, 1e-6));

    var right_sentinel: f32[4] = [42.0; 4];
    let n_m1 = kometa_dsp::dsp_interleaved_to_planar_f32(mono_in, 1, left[0..3], right_sentinel[0..0]);
    assert(n_m1 == 3);
    assert(approx_eq_f32(left[0], 0.25, 1e-6) && approx_eq_f32(left[1], -0.5, 1e-6));
    assert(right_sentinel[0] == 42.0);

    // 4. Multichannel (channels = 4): extracts channel 0 and channel 1.
    var quad_in: f32[8] = [0.1, 0.2, 0.3, 0.4, -0.5, -0.6, 0.7, 0.8];
    let n_q = kometa_dsp::dsp_interleaved_to_planar_f32(quad_in, 4, left, right);
    assert(n_q == 2);
    assert(approx_eq_f32(left[0], 0.1, 1e-6) && approx_eq_f32(right[0], 0.2, 1e-6));
    assert(approx_eq_f32(left[1], -0.5, 1e-6) && approx_eq_f32(right[1], -0.6, 1e-6));

    // 5. StereoResampler.resample_to_planar unity (48k -> 48k), stereo and mono.
    var rs_unity, ok_u = kometa_dsp::resampler_init(48000, 48000);
    assert(ok_u);
    var u_in: f32[128] = [0.0; 128];
    for f in 0..64 {
        let ph = kometa_dsp::DSP_TAU * 1000.0 * f / 48000.0;
        u_in[f * 2] = kometa_dsp::dsp_sin(ph) as f32;
        u_in[f * 2 + 1] = kometa_dsp::dsp_cos(ph) as f32;
    }
    var u_l: f32[64] = [0.0; 64];
    var u_r: f32[64] = [0.0; 64];
    let res_u = rs_unity.resample_to_planar(u_in, u_l, u_r);
    assert(res_u.in_frames_consumed == 64 && res_u.out_frames_written == 64);
    for f in 0..64 {
        assert(u_l[f] == u_in[f * 2]);
        assert(u_r[f] == u_in[f * 2 + 1]);
    }

    // 6. Upsample 44100 -> 48000: resample_to_planar matches process_stereo + deinterleave bit-for-bit.
    var rs_inter, ok_ri = kometa_dsp::resampler_init(44100, 48000);
    var rs_plan, ok_rp = kometa_dsp::resampler_init(44100, 48000);
    assert(ok_ri && ok_rp);

    var in_44k:      f32[882] = [0.0; 882];
    var in_mono_44k: f32[441] = [0.0; 441];
    for n in 0..441 {
        let t = (n as f64) / 44100.0;
        let sl = kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
        let sr = kometa_dsp::dsp_cos(kometa_dsp::DSP_TAU * 1000.0 * t) as f32;
        in_44k[n * 2] = sl;
        in_44k[n * 2 + 1] = sr;
        in_mono_44k[n] = sl;
    }

    var out_inter:  f32[1024] = [0.0; 1024];
    var ref_left:   f32[512]  = [0.0; 512];
    var ref_right:  f32[512]  = [0.0; 512];
    var plan_left:  f32[512]  = [0.0; 512];
    var plan_right: f32[512]  = [0.0; 512];

    let r_i = rs_inter.process_stereo(in_44k, out_inter);
    let r_p = rs_plan.resample_to_planar(in_44k, plan_left, plan_right);
    assert(r_i.in_frames_consumed == r_p.in_frames_consumed);
    assert(r_i.out_frames_written == r_p.out_frames_written);
    assert(r_p.out_frames_written > 470);

    let deint_n = kometa_dsp::dsp_interleaved_to_planar_f32(
        out_inter[0..(r_i.out_frames_written * 2)],
        2,
        ref_left,
        ref_right,
    );
    assert(deint_n == r_p.out_frames_written);
    for f in 0..r_p.out_frames_written {
        assert(plan_left[f] == ref_left[f]);
        assert(plan_right[f] == ref_right[f]);
    }

    // 7. Mono resample_to_planar (channels = 1) with empty right channel and non-empty right mirroring.
    var rs_mono, ok_rm = kometa_dsp::resampler_init(44100, 48000);
    assert(ok_rm);
    var mono_out_l: f32[512] = [0.0; 512];
    var empty_r:    f32[1]   = [0.0; 1];
    let r_m = rs_mono.resample_to_planar(in_mono_44k, mono_out_l, empty_r[0..0], 1);
    assert(r_m.in_frames_consumed == r_p.in_frames_consumed);
    assert(r_m.out_frames_written == r_p.out_frames_written);
    for f in 0..r_m.out_frames_written {
        assert(mono_out_l[f] == plan_left[f]);
    }

    // 7b. Mono resample_to_planar mirroring into non-empty out_right (unity 48k and resampled 44.1k->48k).
    var rs_mono_u, ok_rmu = kometa_dsp::resampler_init(48000, 48000);
    assert(ok_rmu);
    var mono_u_in: f32[64] = [0.0; 64];
    for f in 0..64 {
        mono_u_in[f] = u_in[f * 2];
    }
    var mono_u_l: f32[64] = [0.0; 64];
    var mono_u_r: f32[64] = [0.0; 64];
    let r_mu = rs_mono_u.resample_to_planar(mono_u_in, mono_u_l, mono_u_r, 1);
    assert(r_mu.in_frames_consumed == 64 && r_mu.out_frames_written == 64);
    for f in 0..64 {
        assert(mono_u_l[f] == mono_u_in[f]);
        assert(mono_u_r[f] == mono_u_in[f]);
    }

    var rs_mono_mir, ok_rmm = kometa_dsp::resampler_init(44100, 48000);
    assert(ok_rmm);
    var mono_m_l: f32[512] = [0.0; 512];
    var mono_m_r: f32[512] = [0.0; 512];
    let r_mm = rs_mono_mir.resample_to_planar(in_mono_44k, mono_m_l, mono_m_r, 1);
    assert(r_mm.in_frames_consumed == r_p.in_frames_consumed);
    assert(r_mm.out_frames_written == r_p.out_frames_written);
    for f in 0..r_mm.out_frames_written {
        assert(mono_m_l[f] == plan_left[f]);
        assert(mono_m_r[f] == plan_left[f]);
    }

    // 7c. Stereo (channels = 2) with empty out_right returns 0 frames cleanly.
    var rs_st_empty, ok_rse = kometa_dsp::resampler_init(44100, 48000);
    assert(ok_rse);
    let r_st_empty = rs_st_empty.resample_to_planar(in_44k, mono_m_l, empty_r[0..0], 2);
    assert(r_st_empty.in_frames_consumed == 0 && r_st_empty.out_frames_written == 0);

    // 7d. Odd-length in_pcm with channels = 2 ignores trailing unpaired sample.
    var odd_in_44k: f32[883] = [0.0; 883];
    for i in 0..882 {
        odd_in_44k[i] = in_44k[i];
    }
    odd_in_44k[882] = 999.0;
    var rs_odd, ok_rodd = kometa_dsp::resampler_init(44100, 48000);
    assert(ok_rodd);
    var odd_l: f32[512] = [0.0; 512];
    var odd_r: f32[512] = [0.0; 512];
    let r_odd = rs_odd.resample_to_planar(odd_in_44k, odd_l, odd_r, 2);
    assert(r_odd.in_frames_consumed == r_p.in_frames_consumed);
    assert(r_odd.out_frames_written == r_p.out_frames_written);
    for f in 0..r_odd.out_frames_written {
        assert(odd_l[f] == plan_left[f]);
        assert(odd_r[f] == plan_right[f]);
    }

    // 7e. Multichannel stride (channels = 4) extracts ch0 and ch1 (unity and resampled).
    var quad_44k: f32[1764] = [0.0; 1764];
    for n in 0..441 {
        quad_44k[n * 4] = in_44k[n * 2];
        quad_44k[n * 4 + 1] = in_44k[n * 2 + 1];
        quad_44k[n * 4 + 2] = 0.99;
        quad_44k[n * 4 + 3] = -0.99;
    }
    var rs_quad, ok_rq = kometa_dsp::resampler_init(44100, 48000);
    assert(ok_rq);
    var q_l: f32[512] = [0.0; 512];
    var q_r: f32[512] = [0.0; 512];
    let r_quad = rs_quad.resample_to_planar(quad_44k, q_l, q_r, 4);
    assert(r_quad.in_frames_consumed == r_p.in_frames_consumed);
    assert(r_quad.out_frames_written == r_p.out_frames_written);
    for f in 0..r_quad.out_frames_written {
        assert(q_l[f] == plan_left[f]);
        assert(q_r[f] == plan_right[f]);
    }

    var rs_quad_u, ok_rqu = kometa_dsp::resampler_init(48000, 48000);
    assert(ok_rqu);
    var qu_l: f32[2] = [0.0; 2];
    var qu_r: f32[2] = [0.0; 2];
    let r_qu = rs_quad_u.resample_to_planar(quad_in, qu_l, qu_r, 4);
    assert(r_qu.in_frames_consumed == 2 && r_qu.out_frames_written == 2);
    assert(approx_eq_f32(qu_l[0], 0.1, 1e-6) && approx_eq_f32(qu_r[0], 0.2, 1e-6));
    assert(approx_eq_f32(qu_l[1], -0.5, 1e-6) && approx_eq_f32(qu_r[1], -0.6, 1e-6));

    // 8. Chunked resample_to_planar invariance (17-frame output chunks) + invalid channels.
    var rs_chunk, ok_rc = kometa_dsp::resampler_init(44100, 48000);
    assert(ok_rc);
    var c_left:  f32[512] = [0.0; 512];
    var c_right: f32[512] = [0.0; 512];
    var in_off:  i64      = 0;
    var out_off: i64      = 0;
    while true {
        let out_end = min(out_off + 17, 512);
        let r = rs_chunk.resample_to_planar(
            in_44k[(in_off * 2)..in_44k.len],
            c_left[out_off..out_end],
            c_right[out_off..out_end],
        );
        in_off += r.in_frames_consumed;
        out_off += r.out_frames_written;
        if r.in_frames_consumed == 0 && r.out_frames_written == 0 {
            break;
        }
    }
    assert(in_off == 441);
    assert(out_off == r_p.out_frames_written);
    for f in 0..out_off {
        assert(approx_eq_f32(c_left[f], plan_left[f], 1e-6));
        assert(approx_eq_f32(c_right[f], plan_right[f], 1e-6));
    }

    let r_bad_ch = rs_chunk.resample_to_planar(in_44k, c_left, c_right, 0);
    assert(r_bad_ch.in_frames_consumed == 0 && r_bad_ch.out_frames_written == 0);
    let r_empty_out = rs_chunk.resample_to_planar(in_44k, c_left[0..0], c_right[0..0]);
    assert(r_empty_out.in_frames_consumed == 0 && r_empty_out.out_frames_written == 0);
}

// Non-inline caller passing dynamic `f32[>..]` slices and runtime `ch: i64` to match external callers (e.g. anser).
fn verify_dynamic_caller(in_pcm: const f32[:], ch: i64, out_l: f32[:], out_r: f32[:]) -> i64 {
    let copied = kometa_dsp::dsp_interleaved_to_planar_f32(in_pcm, ch, out_l, out_r);
    assert(copied > 0);
    var rs, ok = kometa_dsp::resampler_init(44100, 48000);
    assert(ok);
    let res = rs.resample_to_planar(in_pcm, out_l, out_r, ch);
    assert(res.out_frames_written > 0);
    return res.out_frames_written;
}

fn test_dynamic_slices_and_runtime_channels() {
    var dyn_in:    f32[>..] = [];
    var dyn_l:     f32[>..] = [];
    var dyn_r:     f32[>..] = [];
    var dyn_bytes: u8[>..]  = [];

    dyn_l.resize(128, 0.0);
    dyn_r.resize(128, 0.0);
    dyn_bytes.resize(64, 0);

    // Runtime channels = 1, 2, 4 over dynamic growable `f32[>..]` slices.
    const ch_cases: i64[3] = [1, 2, 4];
    for ch in ch_cases {
        dyn_in.clear();
        for f in 0..64 {
            for c in 0..ch {
                dyn_in.push((f + c) * 0.01);
            }
        }
        let written = verify_dynamic_caller(dyn_in[..], ch, dyn_l[..], dyn_r[..]);
        assert(written >= 60);
    }

    // Dynamic FFT byte helpers over opaque `f32[>..]` / `u8[>..]` slices.
    var plan = kometa_dsp::FftPlan {};
    var ws = kometa_dsp::FftWorkspace {};
    assert(plan.init(64, kometa_dsp::FftWindowKind.Blackman));
    var pcm64: f32[>..] = [];
    pcm64.resize(64, 0.0);
    fill_sine(pcm64[..], 1500.0, 48000.0, 0.5);
    let bins, ok = plan.analyze_pcm(ws, pcm64[..], 0.0);
    assert(ok && bins == 33);
    assert(kometa_dsp::fft_byte_frequency_data(ws.mag_db[0..bins], -100.0, -30.0, dyn_bytes[0..32]));
    assert(kometa_dsp::fft_byte_time_domain_data(pcm64[..], dyn_bytes[..]));
}

fn main() {
    test_biquad_frequency_response();
    test_fft_blackman_and_byte_helpers();
    test_mixer_planar_and_resample_to_planar();
    test_dynamic_slices_and_runtime_channels();
    print("dsp webaudio tests ok\n");
}
