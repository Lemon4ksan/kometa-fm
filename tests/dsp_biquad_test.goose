// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp biquad tests ok
import std;
import kometa_dsp from "..";

fn approx_eq(a: f64, b: f64, tol: f64) -> bool {
    let diff = a - b;
    let mag = if diff < 0.0 { -diff } else { diff };
    return mag <= tol;
}

fn is_identity_coeffs(c: const kometa_dsp::BiquadCoeffs&) -> bool {
    return c.b0 == 1.0 && c.b1 == 0.0 && c.b2 == 0.0 && c.a1 == 0.0 && c.a2 == 0.0;
}

// Measures steady-state gain (in dB) of a single biquad stage by driving a unit sine wave
// through `BiquadCoeffs.process_mono` in 480-sample blocks (warmup + exact-cycle RMS window).
fn measure_sine_rms_db(c: const kometa_dsp::BiquadCoeffs&, sample_rate: f64, freq_hz: f64) -> f64 {
    var st = kometa_dsp::BiquadState { .. };
    var buf: f32[480] = [0.0; 480];
    let phase_inc = kometa_dsp::DSP_TAU * freq_hz / sample_rate;
    var sample_idx: i64 = 0;

    // Warmup: 10 blocks = 4800 samples (~100 ms at 48 kHz).
    for _ in 0..10 {
        for i in 0..480 {
            let phase = sample_idx * phase_inc;
            buf[i] = kometa_dsp::dsp_sin(phase) as f32;
            sample_idx += 1;
        }
        c.process_mono(st, buf);
    }

    // Measurement window: 10 blocks = 4800 samples (exact integer cycles for multiples of 10 Hz at 48 kHz).
    var in_sq:  f64 = 0.0;
    var out_sq: f64 = 0.0;
    for _ in 0..10 {
        for i in 0..480 {
            let phase = sample_idx * phase_inc;
            let x = kometa_dsp::dsp_sin(phase) as f32;
            let xd = x as f64;
            in_sq += xd * xd;
            buf[i] = x;
            sample_idx += 1;
        }
        c.process_mono(st, buf);
        for i in 0..480 {
            let yd = buf[i] as f64;
            out_sq += yd * yd;
        }
    }

    let in_rms = kometa_dsp::dsp_sqrt(in_sq / 4800.0);
    let out_rms = kometa_dsp::dsp_sqrt(out_sq / 4800.0);
    return kometa_dsp::dsp_lin_to_db(out_rms / in_rms);
}

// Measures steady-state gain (in dB) of two cascaded biquad stages on a unit sine wave.
fn measure_cascade_rms_db(
    c1:          const kometa_dsp::BiquadCoeffs&,
    c2:          const kometa_dsp::BiquadCoeffs&,
    sample_rate: f64,
    freq_hz:     f64,
) -> f64 {
    var st1 = kometa_dsp::BiquadState { .. };
    var st2 = kometa_dsp::BiquadState { .. };
    var buf: f32[441] = [0.0; 441];
    let phase_inc = kometa_dsp::DSP_TAU * freq_hz / sample_rate;
    var sample_idx: i64 = 0;

    // Warmup: 12 blocks = 5292 samples (~110-120 ms).
    for _ in 0..12 {
        for i in 0..441 {
            let phase = sample_idx * phase_inc;
            buf[i] = kometa_dsp::dsp_sin(phase) as f32;
            sample_idx += 1;
        }
        c1.process_mono(st1, buf);
        c2.process_mono(st2, buf);
    }

    // Measurement window: 10 blocks = 4410 samples (0.1 s at 44.1 kHz, ~0.092 s at 48 kHz).
    var in_sq:  f64 = 0.0;
    var out_sq: f64 = 0.0;
    for _ in 0..10 {
        for i in 0..441 {
            let phase = sample_idx * phase_inc;
            let x = kometa_dsp::dsp_sin(phase) as f32;
            let xd = x as f64;
            in_sq += xd * xd;
            buf[i] = x;
            sample_idx += 1;
        }
        c1.process_mono(st1, buf);
        c2.process_mono(st2, buf);
        for i in 0..441 {
            let yd = buf[i] as f64;
            out_sq += yd * yd;
        }
    }

    let in_rms = kometa_dsp::dsp_sqrt(in_sq / 4410.0);
    let out_rms = kometa_dsp::dsp_sqrt(out_sq / 4410.0);
    return kometa_dsp::dsp_lin_to_db(out_rms / in_rms);
}

fn test_invalid_design_params() {
    var zero: f64 = 0.0;
    var one:  f64 = 1.0;
    let nan_val = zero / zero;
    let inf_val = one / zero;

    // Invalid sample rates.
    let c1, ok1 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Lowpass, 0.0, 1000.0, 0.707);
    assert(!ok1 && is_identity_coeffs(c1));
    let c2, ok2 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Lowpass, -48000.0, 1000.0, 0.707);
    assert(!ok2 && is_identity_coeffs(c2));
    let c3, ok3 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Lowpass, nan_val, 1000.0, 0.707);
    assert(!ok3 && is_identity_coeffs(c3));

    // Invalid cutoff frequencies (<= 0 or >= Nyquist).
    let c4, ok4 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Highpass, 48000.0, 0.0, 0.707);
    assert(!ok4 && is_identity_coeffs(c4));
    let c5, ok5 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Highpass, 48000.0, -500.0, 0.707);
    assert(!ok5 && is_identity_coeffs(c5));
    let c6, ok6 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Highpass, 48000.0, 24000.0, 0.707);
    assert(!ok6 && is_identity_coeffs(c6));
    let c7, ok7 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Highpass, 48000.0, 30000.0, 0.707);
    assert(!ok7 && is_identity_coeffs(c7));

    // Invalid Q and non-finite gain.
    let c8, ok8 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Bandpass, 48000.0, 1000.0, 0.0);
    assert(!ok8 && is_identity_coeffs(c8));
    let c9, ok9 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Bandpass, 48000.0, 1000.0, -1.0);
    assert(!ok9 && is_identity_coeffs(c9));
    let c10, ok10 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Peaking, 48000.0, 1000.0, 1.0, nan_val);
    assert(!ok10 && is_identity_coeffs(c10));
    let c11, ok11 = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Peaking, 48000.0, 1000.0, inf_val, 6.0);
    assert(!ok11 && is_identity_coeffs(c11));

    // Invalid ITU K-weighting sample rates.
    let kp_bad1, kp_ok1 = kometa_dsp::biquad_itu_k_pre(0.0);
    assert(!kp_ok1 && is_identity_coeffs(kp_bad1));
    let kp_bad2, kp_ok2 = kometa_dsp::biquad_itu_k_pre(3000.0);
    assert(!kp_ok2 && is_identity_coeffs(kp_bad2));
    let kp_bad3, kp_ok3 = kometa_dsp::biquad_itu_k_pre(nan_val);
    assert(!kp_ok3 && is_identity_coeffs(kp_bad3));

    let kr_bad1, kr_ok1 = kometa_dsp::biquad_itu_k_rlb(-48000.0);
    assert(!kr_ok1 && is_identity_coeffs(kr_bad1));
    let kr_bad2, kr_ok2 = kometa_dsp::biquad_itu_k_rlb(50.0);
    assert(!kr_ok2 && is_identity_coeffs(kr_bad2));

    // Invalid magnitude queries return DSP_DB_FLOOR.
    let id = kometa_dsp::BiquadCoeffs { .. };
    assert(id.magnitude_db(0.0, 1000.0) == kometa_dsp::DSP_DB_FLOOR);
    assert(id.magnitude_db(48000.0, -1.0) == kometa_dsp::DSP_DB_FLOOR);
    assert(id.magnitude_db(48000.0, 25000.0) == kometa_dsp::DSP_DB_FLOOR);
}

fn test_lowpass_and_highpass() {
    let fs:   f64 = 48000.0;
    let q_bw: f64 = 0.7071067811865475;

    // Butterworth Lowpass at 1000 Hz.
    let lp, ok_lp = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Lowpass, fs, 1000.0, q_bw);
    assert(ok_lp);
    let lp_dc = lp.magnitude_db(fs, 0.0);
    let lp_fc = lp.magnitude_db(fs, 1000.0);
    let lp_4fc = lp.magnitude_db(fs, 4000.0);
    assert(approx_eq(lp_dc, 0.0, 0.01));
    assert(approx_eq(lp_fc, -3.01, 0.05));
    assert(lp_4fc < -23.0);

    let lp_rms_100 = measure_sine_rms_db(lp, fs, 100.0);
    let lp_rms_fc = measure_sine_rms_db(lp, fs, 1000.0);
    let lp_rms_4fc = measure_sine_rms_db(lp, fs, 4000.0);
    assert(approx_eq(lp_rms_100, 0.0, 0.05));
    assert(approx_eq(lp_rms_fc, lp_fc, 0.05));
    assert(approx_eq(lp_rms_4fc, lp_4fc, 0.1));

    // Butterworth Highpass at 1000 Hz.
    let hp, ok_hp = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Highpass, fs, 1000.0, q_bw);
    assert(ok_hp);
    let hp_low = hp.magnitude_db(fs, 250.0);
    let hp_fc = hp.magnitude_db(fs, 1000.0);
    let hp_hi = hp.magnitude_db(fs, 10000.0);
    assert(hp_low < -23.0);
    assert(approx_eq(hp_fc, -3.01, 0.05));
    assert(approx_eq(hp_hi, 0.0, 0.01));

    let hp_rms_low = measure_sine_rms_db(hp, fs, 250.0);
    let hp_rms_fc = measure_sine_rms_db(hp, fs, 1000.0);
    let hp_rms_hi = measure_sine_rms_db(hp, fs, 10000.0);
    assert(approx_eq(hp_rms_low, hp_low, 0.1));
    assert(approx_eq(hp_rms_fc, hp_fc, 0.05));
    assert(approx_eq(hp_rms_hi, hp_hi, 0.05));
}

fn test_bandpass_notch_allpass() {
    let fs:   f64 = 48000.0;
    let q_bw: f64 = 0.7071067811865475;

    // Constant-0-dB-peak Bandpass at 1000 Hz, Q = 2.0.
    let bp, ok_bp = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Bandpass, fs, 1000.0, 2.0);
    assert(ok_bp);
    let bp_lo = bp.magnitude_db(fs, 100.0);
    let bp_fc = bp.magnitude_db(fs, 1000.0);
    let bp_hi = bp.magnitude_db(fs, 8000.0);
    assert(bp_lo < -20.0);
    assert(approx_eq(bp_fc, 0.0, 0.01));
    assert(bp_hi < -20.0);

    let bp_rms_lo = measure_sine_rms_db(bp, fs, 100.0);
    let bp_rms_fc = measure_sine_rms_db(bp, fs, 1000.0);
    let bp_rms_hi = measure_sine_rms_db(bp, fs, 8000.0);
    assert(approx_eq(bp_rms_lo, bp_lo, 0.1));
    assert(approx_eq(bp_rms_fc, 0.0, 0.05));
    assert(approx_eq(bp_rms_hi, bp_hi, 0.1));

    // Notch at 1000 Hz, Q = 4.0 (deep null at center, 0 dB away from center).
    let notch, ok_n = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Notch, fs, 1000.0, 4.0);
    assert(ok_n);
    assert(approx_eq(notch.magnitude_db(fs, 100.0), 0.0, 0.05));
    assert(notch.magnitude_db(fs, 1000.0) <= -100.0);
    assert(approx_eq(notch.magnitude_db(fs, 10000.0), 0.0, 0.05));

    assert(approx_eq(measure_sine_rms_db(notch, fs, 100.0), 0.0, 0.05));
    assert(measure_sine_rms_db(notch, fs, 1000.0) < -60.0);
    assert(approx_eq(measure_sine_rms_db(notch, fs, 10000.0), 0.0, 0.05));

    // Allpass at 1000 Hz (flat 0 dB across all frequencies).
    let ap, ok_ap = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Allpass, fs, 1000.0, q_bw);
    assert(ok_ap);
    assert(approx_eq(ap.magnitude_db(fs, 0.0), 0.0, 0.001));
    assert(approx_eq(ap.magnitude_db(fs, 200.0), 0.0, 0.001));
    assert(approx_eq(ap.magnitude_db(fs, 1000.0), 0.0, 0.001));
    assert(approx_eq(ap.magnitude_db(fs, 5000.0), 0.0, 0.001));
    assert(approx_eq(ap.magnitude_db(fs, 24000.0), 0.0, 0.001));

    assert(approx_eq(measure_sine_rms_db(ap, fs, 200.0), 0.0, 0.05));
    assert(approx_eq(measure_sine_rms_db(ap, fs, 1000.0), 0.0, 0.05));
    assert(approx_eq(measure_sine_rms_db(ap, fs, 5000.0), 0.0, 0.05));
}

fn test_peaking_and_shelves() {
    let fs:   f64 = 48000.0;
    let q_bw: f64 = 0.7071067811865475;

    // Peaking EQ: +6 dB at 1000 Hz, 0 dB at DC and Nyquist.
    let pk, ok_pk = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Peaking, fs, 1000.0, 1.0, 6.0);
    assert(ok_pk);
    assert(approx_eq(pk.magnitude_db(fs, 0.0), 0.0, 0.001));
    assert(approx_eq(pk.magnitude_db(fs, 1000.0), 6.0, 0.01));
    assert(approx_eq(pk.magnitude_db(fs, 24000.0), 0.0, 0.001));

    assert(approx_eq(measure_sine_rms_db(pk, fs, 50.0), 0.0, 0.08));
    assert(approx_eq(measure_sine_rms_db(pk, fs, 1000.0), 6.0, 0.05));
    assert(approx_eq(measure_sine_rms_db(pk, fs, 16000.0), 0.0, 0.08));

    // Peaking cut: -6 dB at 1000 Hz.
    let pk_cut, ok_pk_cut = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Peaking, fs, 1000.0, 1.0, -6.0);
    assert(ok_pk_cut);
    assert(approx_eq(pk_cut.magnitude_db(fs, 1000.0), -6.0, 0.01));

    // LowShelf: +6 dB below 500 Hz (+3 dB midpoint at 500 Hz, 0 dB at Nyquist).
    let ls, ok_ls = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.LowShelf, fs, 500.0, q_bw, 6.0);
    assert(ok_ls);
    assert(approx_eq(ls.magnitude_db(fs, 0.0), 6.0, 0.01));
    assert(approx_eq(ls.magnitude_db(fs, 500.0), 3.0, 0.02));
    assert(approx_eq(ls.magnitude_db(fs, 24000.0), 0.0, 0.01));

    assert(approx_eq(measure_sine_rms_db(ls, fs, 60.0), 6.0, 0.08));
    assert(approx_eq(measure_sine_rms_db(ls, fs, 500.0), 3.0, 0.08));
    assert(approx_eq(measure_sine_rms_db(ls, fs, 8000.0), 0.0, 0.08));

    // HighShelf: +6 dB above 4000 Hz (0 dB at DC, +3 dB midpoint at 4000 Hz, +6 dB at Nyquist).
    let hs, ok_hs = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.HighShelf, fs, 4000.0, q_bw, 6.0);
    assert(ok_hs);
    assert(approx_eq(hs.magnitude_db(fs, 0.0), 0.0, 0.01));
    assert(approx_eq(hs.magnitude_db(fs, 4000.0), 3.0, 0.02));
    assert(approx_eq(hs.magnitude_db(fs, 24000.0), 6.0, 0.01));

    assert(approx_eq(measure_sine_rms_db(hs, fs, 100.0), 0.0, 0.08));
    assert(approx_eq(measure_sine_rms_db(hs, fs, 4000.0), 3.0, 0.08));
    assert(approx_eq(measure_sine_rms_db(hs, fs, 16000.0), 6.0, 0.08));
}

fn test_itu_k_weighting() {
    // 48 kHz: exact ITU-R BS.1770-4 standard table coefficients.
    let pre48, ok_p48 = kometa_dsp::biquad_itu_k_pre(48000.0);
    let rlb48, ok_r48 = kometa_dsp::biquad_itu_k_rlb(48000.0);
    assert(ok_p48 && ok_r48);
    assert(approx_eq(pre48.b0, 1.53512485958697, 1e-13));
    assert(approx_eq(pre48.b1, -2.69169618940638, 1e-13));
    assert(approx_eq(pre48.b2, 1.19839281085285, 1e-13));
    assert(approx_eq(pre48.a1, -1.69065929318241, 1e-13));
    assert(approx_eq(pre48.a2, 0.73248077421585, 1e-13));
    assert(rlb48.b0 == 1.0 && rlb48.b1 == -2.0 && rlb48.b2 == 1.0);
    assert(approx_eq(rlb48.a1, -1.99004745483398, 1e-13));
    assert(approx_eq(rlb48.a2, 0.99007225036621, 1e-13));

    let k48_20 = pre48.magnitude_db(48000.0, 20.0)
        + rlb48.magnitude_db(48000.0, 20.0);
    let k48_1k = pre48.magnitude_db(48000.0, 1000.0)
        + rlb48.magnitude_db(48000.0, 1000.0);
    let k48_10k = pre48.magnitude_db(48000.0, 10000.0)
        + rlb48.magnitude_db(48000.0, 10000.0);

    // ITU-R BS.1770 K-weighting: strong low-cut at 20 Hz (~-13.3 dB), ~+0.70 dB at 1 kHz, ~+4.04 dB at 10 kHz.
    assert(k48_20 < -12.5);
    assert(approx_eq(k48_1k, 0.70, 0.15));
    assert(approx_eq(k48_10k, 4.04, 0.15));

    let k48_rms_1k = measure_cascade_rms_db(pre48, rlb48, 48000.0, 1000.0);
    let k48_rms_10k = measure_cascade_rms_db(pre48, rlb48, 48000.0, 10000.0);
    assert(approx_eq(k48_rms_1k, k48_1k, 0.15));
    assert(approx_eq(k48_rms_10k, k48_10k, 0.15));

    // 44.1 kHz: bilinear-transform derivation must preserve the K-weighting transfer curve.
    let pre44, ok_p44 = kometa_dsp::biquad_itu_k_pre(44100.0);
    let rlb44, ok_r44 = kometa_dsp::biquad_itu_k_rlb(44100.0);
    assert(ok_p44 && ok_r44);
    assert(!approx_eq(pre44.a1, pre48.a1, 1e-3));
    assert(!approx_eq(rlb44.a1, rlb48.a1, 1e-4));

    let k44_20 = pre44.magnitude_db(44100.0, 20.0)
        + rlb44.magnitude_db(44100.0, 20.0);
    let k44_1k = pre44.magnitude_db(44100.0, 1000.0)
        + rlb44.magnitude_db(44100.0, 1000.0);
    let k44_10k = pre44.magnitude_db(44100.0, 10000.0)
        + rlb44.magnitude_db(44100.0, 10000.0);

    assert(k44_20 < -12.5);
    assert(approx_eq(k44_1k, k48_1k, 0.05));
    assert(approx_eq(k44_10k, k48_10k, 0.05));

    let k44_rms_1k = measure_cascade_rms_db(pre44, rlb44, 44100.0, 1000.0);
    let k44_rms_10k = measure_cascade_rms_db(pre44, rlb44, 44100.0, 10000.0);
    assert(approx_eq(k44_rms_1k, k44_1k, 0.15));
    assert(approx_eq(k44_rms_10k, k44_10k, 0.15));

    // 96 kHz bilinear check.
    let pre96, ok_p96 = kometa_dsp::biquad_itu_k_pre(96000.0);
    let rlb96, ok_r96 = kometa_dsp::biquad_itu_k_rlb(96000.0);
    assert(ok_p96 && ok_r96);
    let k96_10k = pre96.magnitude_db(96000.0, 10000.0)
        + rlb96.magnitude_db(96000.0, 10000.0);
    assert(approx_eq(k96_10k, 4.02, 0.15));
}

fn test_stereo_independence_reset_and_nan_recovery() {
    let fs: f64 = 48000.0;
    let coeffs, ok = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Peaking, fs, 1000.0, 2.0, 6.0);
    assert(ok);

    // Stereo independence: active sine on Left, pure silence on Right.
    var stereo = kometa_dsp::BiquadStereo {
        coeffs: coeffs,
        left:   kometa_dsp::BiquadState { .. },
        right:  kometa_dsp::BiquadState { .. },
    };
    var mono_ref_state = kometa_dsp::BiquadState { .. };
    var interleaved: f32[256] = [0.0; 256];
    var mono_ref:    f32[128] = [0.0; 128];

    let phase_inc = kometa_dsp::DSP_TAU * 1000.0 / fs;
    for i in 0..128 {
        let s = kometa_dsp::dsp_sin(i * phase_inc) as f32;
        interleaved[i * 2] = s;
        interleaved[i * 2 + 1] = 0.0;
        mono_ref[i] = s;
    }

    stereo.process_stereo(interleaved);
    coeffs.process_mono(mono_ref_state, mono_ref);

    for i in 0..128 {
        assert(interleaved[i * 2] == mono_ref[i]);
        assert(interleaved[i * 2 + 1] == 0.0);
    }
    assert(stereo.right.z1 == 0.0 && stereo.right.z2 == 0.0);

    // Odd-length stereo buffer leaves trailing unpaired sample untouched.
    stereo.reset();
    assert(stereo.left.z1 == 0.0 && stereo.left.z2 == 0.0);
    assert(stereo.right.z1 == 0.0 && stereo.right.z2 == 0.0);

    var odd_buf: f32[5] = [0.5, -0.25, 0.75, -0.5, 0.12345];
    stereo.process_stereo(odd_buf);
    assert(odd_buf[4] == 0.12345);

    var one_buf: f32[1] = [0.99];
    stereo.process_stereo(one_buf);
    assert(one_buf[0] == 0.99);

    // Denormal flush check.
    var dn_state = kometa_dsp::BiquadState { z1: 1e-30, z2: -1e-30 };
    let dn_out = coeffs.process_sample(dn_state, 0.0);
    assert(kometa_dsp::dsp_is_finite_f32(dn_out));
    assert(dn_state.z1 == 0.0 && dn_state.z2 == 0.0);

    // NaN / +/-Inf input sanitization & steady-state recovery.
    var zero_f32: f32 = 0.0;
    var one_f32:  f32 = 1.0;
    let nan_f32:     f32 = zero_f32 / zero_f32;
    let inf_f32:     f32 = one_f32 / zero_f32;
    let neg_inf_f32: f32 = -one_f32 / zero_f32;
    assert(!kometa_dsp::dsp_is_finite_f32(nan_f32));

    var rec_state = kometa_dsp::BiquadState { .. };
    var idx: i64 = 0;
    for _ in 0..64 {
        let s = kometa_dsp::dsp_sin(idx * phase_inc) as f32;
        let y = coeffs.process_sample(rec_state, s);
        assert(kometa_dsp::dsp_is_finite_f32(y));
        idx += 1;
    }

    // Inject NaN, +Inf, -Inf directly into the active filter.
    let y_nan = coeffs.process_sample(rec_state, nan_f32);
    let y_inf = coeffs.process_sample(rec_state, inf_f32);
    let y_ninf = coeffs.process_sample(rec_state, neg_inf_f32);
    assert(kometa_dsp::dsp_is_finite_f32(y_nan));
    assert(kometa_dsp::dsp_is_finite_f32(y_inf));
    assert(kometa_dsp::dsp_is_finite_f32(y_ninf));
    assert(kometa_dsp::dsp_is_finite(rec_state.z1) && kometa_dsp::dsp_is_finite(rec_state.z2));

    // Continue processing normal audio and verify clean finite non-zero recovery.
    var max_abs: f64 = 0.0;
    for _ in 0..256 {
        let s = kometa_dsp::dsp_sin(idx * phase_inc) as f32;
        let y = coeffs.process_sample(rec_state, s);
        assert(kometa_dsp::dsp_is_finite_f32(y));
        let mag = if y < 0.0 { -(y as f64) } else { y as f64 };
        if mag > max_abs {
            max_abs = mag;
        }
        idx += 1;
    }
    assert(max_abs > 1.5);

    // Corrupted internal state self-heals to zero instead of latching NaN forever.
    var zero_f64: f64 = 0.0;
    rec_state.z1 = zero_f64 / zero_f64;
    let healed = coeffs.process_sample(rec_state, 0.5);
    assert(healed == 0.0);
    assert(rec_state.z1 == 0.0 && rec_state.z2 == 0.0);
    let next_y = coeffs.process_sample(rec_state, 0.5);
    assert(kometa_dsp::dsp_is_finite_f32(next_y) && next_y != 0.0);

    // BiquadState.reset clears state cleanly.
    rec_state.reset();
    assert(rec_state.z1 == 0.0 && rec_state.z2 == 0.0);
}

fn main() {
    test_invalid_design_params();
    test_lowpass_and_highpass();
    test_bandpass_notch_allpass();
    test_peaking_and_shelves();
    test_itu_k_weighting();
    test_stereo_independence_reset_and_nan_recovery();
    print("dsp biquad tests ok\n");
}
