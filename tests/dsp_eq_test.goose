// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp eq tests ok
import std;
import kometa_dsp from "..";

fn approx_eq(a: f64, b: f64, tol: f64) -> bool {
    let diff = a - b;
    let mag = if diff < 0.0 { -diff } else { diff };
    return mag <= tol;
}

fn measure_stereo_rms_db(
    r:           kometa_dsp::EqualizerRack&,
    sample_rate: f64,
    freq_hz:     f64,
) -> f64, f64 {
    var buf: f32[960] = [0.0; 960];
    let phase_inc = kometa_dsp::DSP_TAU * freq_hz / sample_rate;
    var sample_idx: i64 = 0;

    for _ in 0..10 {
        for f in 0..480 {
            let s = kometa_dsp::dsp_sin(sample_idx * phase_inc) as f32;
            buf[f * 2] = s;
            buf[f * 2 + 1] = s;
            sample_idx += 1;
        }
        r.process_stereo(buf[..]);
    }

    var in_sq: f64 = 0.0;
    var l_sq:  f64 = 0.0;
    var r_sq:  f64 = 0.0;
    for _ in 0..10 {
        for f in 0..480 {
            let s = kometa_dsp::dsp_sin(sample_idx * phase_inc) as f32;
            let sd: f64 = s;
            in_sq += sd * sd;
            buf[f * 2] = s;
            buf[f * 2 + 1] = s;
            sample_idx += 1;
        }
        r.process_stereo(buf[..]);
        for f in 0..480 {
            let ld: f64 = buf[f * 2];
            let rd: f64 = buf[f * 2 + 1];
            l_sq += ld * ld;
            r_sq += rd * rd;
        }
    }

    let l_db = kometa_dsp::dsp_lin_to_db(kometa_dsp::dsp_sqrt(l_sq / in_sq));
    let r_db = kometa_dsp::dsp_lin_to_db(kometa_dsp::dsp_sqrt(r_sq / in_sq));
    return l_db, r_db;
}

fn test_modes_and_presets() {
    var r = kometa_dsp::EqualizerRack { .. };
    assert(!r.init(0.0));
    assert(!r.init(-48000.0));
    assert(r.init(48000.0, kometa_dsp::EqMode.Graphic10));
    assert(r.band_count == 10);
    assert(approx_eq(r.bands[0].freq_hz, 31.5, 0.1));
    assert(approx_eq(r.bands[9].freq_hz, 16000.0, 0.1));

    r.set_mode(kometa_dsp::EqMode.Graphic15);
    assert(r.band_count == 15);
    assert(approx_eq(r.bands[0].freq_hz, 25.0, 0.1));
    assert(approx_eq(r.bands[14].freq_hz, 16000.0, 0.1));

    r.set_mode(kometa_dsp::EqMode.Graphic31);
    assert(r.band_count == 31);
    assert(approx_eq(r.bands[0].freq_hz, 20.0, 0.1));
    assert(approx_eq(r.bands[30].freq_hz, 20000.0, 0.1));

    r.load_preset(kometa_dsp::EqPresetKind.BassBoost);
    assert(r.bands[0].gain_db > 0.0);
    assert(r.preamp_db <= 0.0);
    r.load_preset(kometa_dsp::EqPresetKind.Flat);
    assert(approx_eq(r.preamp_db, 0.0, 1e-6));
}

fn test_flat_in_mode_and_parametric_preservation() {
    var r = kometa_dsp::EqualizerRack { .. };
    assert(r.init(48000.0, kometa_dsp::EqMode.Parametric));
    r.set_preamp(-2.5);
    assert(r.add_band(kometa_dsp::EqBand {
        enabled: true,
        channel: kometa_dsp::EqChannel.Left,
        kind:    kometa_dsp::BiquadKind.LowShelf,
        freq_hz: 120.0,
        q:       0.8,
        gain_db: 4.5,
    }) == 0);
    assert(r.add_band(kometa_dsp::EqBand {
        enabled: true,
        channel: kometa_dsp::EqChannel.All,
        kind:    kometa_dsp::BiquadKind.HighShelf,
        freq_hz: 8500.0,
        q:       0.71,
        gain_db: -2.0,
    }) == 1);

    // Flat in Parametric keeps Parametric mode & band definitions, zeroing only gains and preamp.
    r.load_preset(kometa_dsp::EqPresetKind.Flat);
    assert(r.mode == kometa_dsp::EqMode.Parametric);
    assert(r.band_count == 2);
    assert(approx_eq(r.preamp_db, 0.0, 1e-6));
    assert(approx_eq(r.bands[0].freq_hz, 120.0, 1e-4) && approx_eq(r.bands[0].gain_db, 0.0, 1e-6));
    assert(r.bands[0].kind == kometa_dsp::BiquadKind.LowShelf && r.bands[0].channel == kometa_dsp::EqChannel.Left);
    assert(approx_eq(r.bands[1].freq_hz, 8500.0, 1e-4) && approx_eq(r.bands[1].gain_db, 0.0, 1e-6));

    // Restore non-zero Parametric gains, visit Graphic10/Graphic15/Graphic31 via set_mode, then return to Parametric.
    var b0 = r.bands[0];
    b0.gain_db = 4.5;
    assert(r.set_band(0, b0));
    r.set_preamp(-2.5);
    r.set_mode(kometa_dsp::EqMode.Graphic10);
    assert(r.mode == kometa_dsp::EqMode.Graphic10 && r.band_count == 10);
    assert(approx_eq(r.bands[0].gain_db, 0.0, 1e-6));
    r.set_mode(kometa_dsp::EqMode.Graphic15);
    assert(r.band_count == 15);
    r.set_mode(kometa_dsp::EqMode.Graphic31);
    assert(r.band_count == 31);
    r.set_mode(kometa_dsp::EqMode.Parametric);
    assert(r.mode == kometa_dsp::EqMode.Parametric);
    assert(r.band_count == 2);
    assert(approx_eq(r.preamp_db, -2.5, 1e-6));
    assert(approx_eq(r.bands[0].freq_hz, 120.0, 1e-4) && approx_eq(r.bands[0].q, 0.8, 1e-4));
    assert(approx_eq(r.bands[0].gain_db, 4.5, 1e-6));
    assert(r.bands[0].kind == kometa_dsp::BiquadKind.LowShelf && r.bands[0].channel == kometa_dsp::EqChannel.Left);
    assert(approx_eq(r.bands[1].freq_hz, 8500.0, 1e-4));

    // flatten() zeroes gains and preamp without wiping Parametric bands.
    r.flatten();
    assert(r.mode == kometa_dsp::EqMode.Parametric && r.band_count == 2);
    assert(approx_eq(r.preamp_db, 0.0, 1e-6));
    assert(approx_eq(r.bands[0].gain_db, 0.0, 1e-6));

    // load_preset in Parametric adapts in place without switching away from Parametric.
    r.load_preset(kometa_dsp::EqPresetKind.Warm);
    assert(r.mode == kometa_dsp::EqMode.Parametric);
    assert(r.band_count == 4);
    assert(r.preamp_db <= 0.0);

    // parse_apo_config clears stale saved Parametric snapshot before subsequent Graphic roundtrips.
    var r_apo = kometa_dsp::EqualizerRack { .. };
    assert(r_apo.init(48000.0, kometa_dsp::EqMode.Parametric));
    assert(r_apo.add_band(kometa_dsp::EqBand { freq_hz: 111.0, gain_db: 3.0, .. }) == 0);
    r_apo.set_mode(kometa_dsp::EqMode.Graphic10);
    assert(r_apo.parse_apo_config("Preamp: -1.0 dB\nFilter 1: ON PK Fc 777 Hz Gain 2.5 dB Q 1.5\n"));
    r_apo.set_mode(kometa_dsp::EqMode.Graphic10);
    r_apo.set_mode(kometa_dsp::EqMode.Parametric);
    assert(r_apo.band_count == 1 && approx_eq(r_apo.bands[0].freq_hz, 777.0, 1e-3));
}

fn test_parametric_response_and_processing() {
    var r = kometa_dsp::EqualizerRack { .. };
    assert(r.init(48000.0, kometa_dsp::EqMode.Parametric));
    r.set_preamp(-2.0);
    let idx0 = r.add_band(kometa_dsp::EqBand {
        enabled: true,
        channel: kometa_dsp::EqChannel.All,
        kind:    kometa_dsp::BiquadKind.Peaking,
        freq_hz: 1000.0,
        q:       1.41421356,
        gain_db: 6.0,
    });
    assert(idx0 == 0);
    let idx1 = r.add_band(kometa_dsp::EqBand {
        enabled: true,
        channel: kometa_dsp::EqChannel.Left,
        kind:    kometa_dsp::BiquadKind.Peaking,
        freq_hz: 4000.0,
        q:       2.0,
        gain_db: -6.0,
    });
    assert(idx1 == 1);

    let freqs: f32[3] = [100.0, 1000.0, 4000.0];
    var mag_db:   f32[3] = [0.0; 3];
    var phase_rd: f32[3] = [0.0; 3];
    let peak_db = r.eval_response(freqs[..], mag_db[..], phase_rd[..]);
    assert(approx_eq(mag_db[1], 3.88, 0.15));
    assert(peak_db >= mag_db[1] - 1e-4 && peak_db > 3.8);
    assert(r.recommended_preamp_db() <= -5.8);

    let l_1k, r_1k = measure_stereo_rms_db(r, 48000.0, 1000.0);
    assert(approx_eq(l_1k, 4.0, 0.35));
    assert(approx_eq(r_1k, 4.0, 0.35));

    // Left-only -6 dB at 4 kHz: left should be ~ -8 dB (preamp -2 + -6), right ~ -2 dB.
    let l_4k, r_4k = measure_stereo_rms_db(r, 48000.0, 4000.0);
    assert(approx_eq(l_4k, -8.0, 0.45));
    assert(approx_eq(r_4k, -2.0, 0.45));

    // Bypass should restore ~0 dB on both channels.
    r.set_bypass(true);
    let l_byp, r_byp = measure_stereo_rms_db(r, 48000.0, 1000.0);
    assert(approx_eq(l_byp, 0.0, 0.1));
    assert(approx_eq(r_byp, 0.0, 0.1));
    r.set_bypass(false);

    assert(r.remove_band(0));
    assert(r.band_count == 1);
    assert(!r.remove_band(5));
}

fn test_apo_config_roundtrip_and_malformed() {
    var r = kometa_dsp::EqualizerRack { .. };
    assert(r.init(48000.0, kometa_dsp::EqMode.Parametric));

    let cfg = "# Equalizer APO test\r\nPreamp: -4.5 dB\r\nChannel: ALL\r\nFilter 1: ON PK Fc 1000 Hz Gain 4.5 dB Q 1.41\r\nChannel: L\r\nFilter 2: ON LS Fc 120 Hz Gain -3.0 dB Q 0.71\r\nChannel: R\r\nFilter 3: OFF HS Fc 8000 Hz Gain 2.0 dB\r\n";

    assert(r.parse_apo_config(cfg));
    assert(approx_eq(r.preamp_db, -4.5, 1e-4));
    assert(r.band_count == 3);
    assert(r.bands[0].enabled && r.bands[0].channel == kometa_dsp::EqChannel.All);
    assert(r.bands[0].kind == kometa_dsp::BiquadKind.Peaking && approx_eq(r.bands[0].freq_hz, 1000.0, 1e-4));
    assert(r.bands[1].channel == kometa_dsp::EqChannel.Left && r.bands[1].kind == kometa_dsp::BiquadKind.LowShelf);
    assert(!r.bands[2].enabled && r.bands[2].channel == kometa_dsp::EqChannel.Right);

    var out: u8[2048] = [0; 2048];
    let n, ok = r.format_apo_config(out[..]);
    assert(ok && n > 0);

    var r2 = kometa_dsp::EqualizerRack { .. };
    assert(r2.init(48000.0, kometa_dsp::EqMode.Parametric));
    assert(r2.parse_apo_config(out[0..n]));
    assert(r2.band_count == 3);
    assert(approx_eq(r2.preamp_db, -4.5, 1e-3));
    assert(approx_eq(r2.bands[0].freq_hz, 1000.0, 1e-3));

    // Malformed / out-of-Nyquist lines must fail closed and preserve existing state.
    assert(!r2.parse_apo_config("Filter 1: ON PK Fc 25000 Hz Gain 3 dB Q 1.0\n"));
    assert(!r2.parse_apo_config("Filter 1: ON PK Fc 24000 Hz Gain 3 dB Q 1.0\n"));
    assert(!r2.parse_apo_config("Filter 1: ON BOGUS Fc 1000 Hz Gain 3 dB Q 1.0\n"));
    assert(!r2.parse_apo_config("Filter 1: ON PK Fc 1000 Hz Gain 3 dB Q -1.0\n"));
    assert(!r2.parse_apo_config("Filter 1: ON PK Fc 1000 Hz Gain 3 dB Q 0\n"));
    assert(!r2.parse_apo_config("Preamp: NaN dB\n"));
    assert(!r2.parse_apo_config("Preamp: Inf dB\n"));
    assert(r2.band_count == 3);
    assert(approx_eq(r2.preamp_db, -4.5, 1e-3));

    // Channel: L R maps cleanly to EqChannel.All.
    assert(r2.parse_apo_config("Channel: L R\nFilter 1: ON PK Fc 500 Hz Gain 2 dB Q 1.0\n"));
    assert(r2.bands[0].channel == kometa_dsp::EqChannel.All);
}

fn test_split_channel_eval_precision_low_sr_and_narrow_q() {
    // 1. Split L/R independent +6 dB bands must report ~6 dB under EqChannel.All, not 12 dB.
    var r = kometa_dsp::EqualizerRack { .. };
    assert(r.init(48000.0, kometa_dsp::EqMode.Parametric));
    assert(r.add_band(kometa_dsp::EqBand {
        channel: kometa_dsp::EqChannel.Left,
        kind:    kometa_dsp::BiquadKind.Peaking,
        freq_hz: 1000.0,
        q:       1.41421356,
        gain_db: 6.0,
        ..
    }) == 0);
    assert(r.add_band(kometa_dsp::EqBand {
        channel: kometa_dsp::EqChannel.Right,
        kind:    kometa_dsp::BiquadKind.Peaking,
        freq_hz: 1000.0,
        q:       1.41421356,
        gain_db: 6.0,
        ..
    }) == 1);
    let f1k: f32[1] = [1000.0];
    var m1k: f32[1] = [0.0];
    var p1k: f32[1] = [0.0];
    let pk = r.eval_response(f1k[..], m1k[..], p1k[..]);
    assert(approx_eq(m1k[0], 6.0, 0.1));
    assert(approx_eq(pk, 6.0, 0.1));

    // 2. Narrow high-Q boost between 64-pt grid steps must still be caught by recommended_preamp_db.
    assert(r.init(48000.0, kometa_dsp::EqMode.Parametric));
    assert(r.add_band(kometa_dsp::EqBand {
        channel: kometa_dsp::EqChannel.All,
        kind:    kometa_dsp::BiquadKind.Peaking,
        freq_hz: 1137.0,
        q:       30.0,
        gain_db: 12.0,
        ..
    }) == 0);
    assert(r.recommended_preamp_db() <= -11.5);

    // 3. Roundtrip precision preserves Graphic31 Q (4.318) and near-Nyquist Fc (19999.996 @ 40 kHz).
    assert(r.init(40000.0, kometa_dsp::EqMode.Parametric));
    assert(r.add_band(kometa_dsp::EqBand {
        kind:    kometa_dsp::BiquadKind.Peaking,
        freq_hz: 19999.996,
        q:       4.318,
        gain_db: 3.0,
        ..
    }) == 0);
    var txt: u8[1024] = [0; 1024];
    let n, fmt_ok = r.format_apo_config(txt[..]);
    assert(fmt_ok && n > 0);
    var r_rt = kometa_dsp::EqualizerRack { .. };
    assert(r_rt.init(40000.0, kometa_dsp::EqMode.Parametric));
    assert(r_rt.parse_apo_config(txt[0..n]));
    assert(approx_eq(r_rt.bands[0].q, 4.318, 0.0005));

    // 4. Low sample rate (8000 Hz) Graphic31 preserves nominal ISO frequencies and disables >= 4000 Hz.
    assert(r.init(8000.0, kometa_dsp::EqMode.Graphic31));
    assert(approx_eq(r.bands[30].freq_hz, 20000.0, 0.1));
    assert(!r.bands[30].enabled && !r.valid[30]);
    assert(r.valid[0] && approx_eq(r.bands[0].freq_hz, 20.0, 0.1));
}

fn measure_k_weighted_loudness_db(r: const kometa_dsp::EqualizerRack&) -> f64 {
    let k_pre, pre_ok = kometa_dsp::biquad_itu_k_pre(r.sample_rate);
    let k_rlb, rlb_ok = kometa_dsp::biquad_itu_k_rlb(r.sample_rate);
    assert(pre_ok && rlb_ok);
    var freqs: f32[64] = [0.0; 64];
    var mag:   f32[64] = [0.0; 64];
    var ph:    f32[64] = [0.0; 64];
    let log_lo = kometa_dsp::dsp_log2(20.0);
    let log_span = kometa_dsp::dsp_log2(20000.0) - log_lo;
    for i in 0..64 {
        freqs[i] = kometa_dsp::dsp_exp2(log_lo + log_span * (i / 63.0)) as f32;
    }
    let _ = r.eval_response(freqs[..], mag[..], ph[..]);
    var w_sum:  f64 = 0.0;
    var wg_sum: f64 = 0.0;
    for i in 0..64 {
        let fh: f64 = freqs[i];
        let mp, _ = k_pre.frequency_response(r.sample_rate, fh);
        let mr, _ = k_rlb.frequency_response(r.sample_rate, fh);
        let w = (mp * mr) * (mp * mr);
        let lg = kometa_dsp::dsp_db_to_lin(mag[i]);
        w_sum += w;
        wg_sum += w * lg * lg;
    }
    return kometa_dsp::dsp_lin_to_db(kometa_dsp::dsp_sqrt(wg_sum / w_sum));
}

fn eval_grid_peak_db(r: const kometa_dsp::EqualizerRack&) -> f64 {
    var freqs: f32[64] = [0.0; 64];
    var mag:   f32[64] = [0.0; 64];
    var ph:    f32[64] = [0.0; 64];
    let log_lo = kometa_dsp::dsp_log2(20.0);
    let log_span = kometa_dsp::dsp_log2(min(20000.0, 0.49 * r.sample_rate)) - log_lo;
    for i in 0..64 {
        freqs[i] = kometa_dsp::dsp_exp2(log_lo + log_span * (i / 63.0)) as f32;
    }
    return r.eval_response(freqs[..], mag[..], ph[..]);
}

fn test_presets_across_all_modes() {
    let modes: kometa_dsp::EqMode[4] = [
        kometa_dsp::EqMode.Parametric,
        kometa_dsp::EqMode.Graphic10,
        kometa_dsp::EqMode.Graphic15,
        kometa_dsp::EqMode.Graphic31,
    ];
    let presets: kometa_dsp::EqPresetKind[5] = [
        kometa_dsp::EqPresetKind.Flat,
        kometa_dsp::EqPresetKind.Warm,
        kometa_dsp::EqPresetKind.Vocal,
        kometa_dsp::EqPresetKind.BassBoost,
        kometa_dsp::EqPresetKind.Radio,
    ];
    let expected_cnt: i64[4] = [4, 10, 15, 31];
    let probes:       f32[6] = [63.0, 250.0, 1000.0, 2000.0, 4000.0, 16000.0];
    var mag: f32[6] = [0.0; 6];
    var ph:  f32[6] = [0.0; 6];

    for mi in 0..4 {
        let mode = modes[mi];
        var loud_min: f64 = 100.0;
        var loud_max: f64 = -100.0;
        for pi in 0..5 {
            let preset = presets[pi];
            var r = kometa_dsp::EqualizerRack { .. };
            assert(r.init(48000.0, mode));
            r.load_preset(preset);

            // Active mode is always preserved rather than forced into Graphic10.
            assert(r.mode == mode);
            if preset == kometa_dsp::EqPresetKind.Flat {
                assert(approx_eq(r.preamp_db, 0.0, 1e-6));
                let pk = eval_grid_peak_db(r);
                assert(approx_eq(pk, 0.0, 1e-4));
                continue;
            }

            if mode == kometa_dsp::EqMode.Parametric {
                let want_cnt: i64 = if preset == kometa_dsp::EqPresetKind.Radio { 5 } else { 4 };
                assert(r.band_count == want_cnt);
            } else {
                assert(r.band_count == expected_cnt[mi]);
                let want_q = match mode {
                    Parametric => kometa_dsp::EQ_DEFAULT_Q,
                    Graphic10 => kometa_dsp::EQ_GRAPHIC10_Q,
                    Graphic15 => kometa_dsp::EQ_GRAPHIC15_Q,
                    Graphic31 => kometa_dsp::EQ_GRAPHIC31_Q,
                };
                assert(approx_eq(r.bands[0].q, want_q, 1e-6));
            }

            // Headroom safety: preamp <= 0, peak <= 0.05 dB across 20 Hz..20 kHz.
            assert(r.preamp_db <= 0.0);
            assert(r.preamp_db <= r.recommended_preamp_db() + 1e-6);
            assert(eval_grid_peak_db(r) <= 0.05);

            // Tonal contour consistency across every mode.
            let _ = r.eval_response(probes[..], mag[..], ph[..]);
            match preset {
                Flat => {},
                Warm => {
                    assert(mag[0] > mag[3] + 2.5);
                },
                Vocal => {
                    assert(mag[2] > mag[0] + 4.0);
                    assert(mag[2] > mag[5] + 3.0);
                },
                BassBoost => {
                    assert(mag[0] > mag[2] + 4.0);
                    assert(mag[5] > mag[2] + 0.3);
                },
                Radio => {
                    assert(mag[0] > mag[1] + 2.0);
                    assert(mag[4] > mag[1] + 2.0);
                },
            }

            // Warm/Vocal/Radio perceived K-weighted loudness stays tightly balanced.
            if preset != kometa_dsp::EqPresetKind.BassBoost {
                let kl = measure_k_weighted_loudness_db(r);
                if kl < loud_min { loud_min = kl; }
                if kl > loud_max { loud_max = kl; }
            }
        }
        assert(loud_max - loud_min <= 1.2);
    }

    // Verify Graphic15 / Graphic31 log-frequency piecewise interpolation on shared & intermediate bands.
    var g15 = kometa_dsp::EqualizerRack { .. };
    assert(g15.init(48000.0, kometa_dsp::EqMode.Graphic15));
    g15.load_preset(kometa_dsp::EqPresetKind.BassBoost);
    // Shared ISO10/ISO15 centers: 63 Hz (idx 2 = 5.0), 250 Hz (idx 5 = 1.5), 1000 Hz (idx 8 = 0.0).
    assert(approx_eq(g15.bands[2].gain_db, 5.0, 1e-6));
    assert(approx_eq(g15.bands[5].gain_db, 1.5, 1e-6));
    assert(approx_eq(g15.bands[8].gain_db, 0.0, 1e-6));
    // Intermediate bands 100 Hz (idx 3) and 160 Hz (idx 4) interpolate smoothly between 5.0 -> 3.5 -> 1.5.
    assert(g15.bands[3].gain_db > 3.5 && g15.bands[3].gain_db < 5.0);
    assert(g15.bands[4].gain_db > 1.5 && g15.bands[4].gain_db < 3.5);

    var g31 = kometa_dsp::EqualizerRack { .. };
    assert(g31.init(48000.0, kometa_dsp::EqMode.Graphic31));
    g31.load_preset(kometa_dsp::EqPresetKind.Vocal);
    // Endpoints < 31.5 Hz clamp to 31.5 Hz (-3.0), > 16 kHz clamp to 16 kHz (-1.0); 1 kHz (idx 17) == +3.5.
    assert(approx_eq(g31.bands[0].gain_db, -3.0, 1e-6));
    assert(approx_eq(g31.bands[17].gain_db, 3.5, 1e-6));
    assert(approx_eq(g31.bands[30].gain_db, -1.0, 1e-6));
}

fn test_switch_mode_preserve_curve() {
    // 1. Graphic10 <-> Graphic15 <-> Graphic31 <-> Graphic10 preserves curve without zeroing.
    var r = kometa_dsp::EqualizerRack { .. };
    assert(r.init(48000.0, kometa_dsp::EqMode.Graphic10));
    r.load_preset(kometa_dsp::EqPresetKind.Warm);
    var g10_orig: f64[10] = [0.0; 10];
    for i in 0..10 { g10_orig[i] = r.bands[i].gain_db; }

    r.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic15);
    assert(r.mode == kometa_dsp::EqMode.Graphic15 && r.band_count == 15);
    assert(approx_eq(r.bands[2].gain_db, 3.0, 1e-6));
    assert(r.preamp_db <= 0.0 && eval_grid_peak_db(r) <= 0.05);

    r.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic31);
    assert(r.mode == kometa_dsp::EqMode.Graphic31 && r.band_count == 31);
    assert(approx_eq(r.bands[5].gain_db, 3.0, 1e-4));
    assert(approx_eq(r.bands[20].gain_db, -1.0, 0.25));
    assert(r.preamp_db <= 0.0 && eval_grid_peak_db(r) <= 0.05);

    r.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic10);
    assert(r.mode == kometa_dsp::EqMode.Graphic10 && r.band_count == 10);
    assert(approx_eq(r.bands[1].gain_db, g10_orig[1], 1e-4));
    assert(approx_eq(r.bands[5].gain_db, g10_orig[5], 1e-4));

    // Direct Graphic10 -> Graphic31 -> Graphic10 roundtrip is exact at all 10 ISO centers.
    r.load_preset(kometa_dsp::EqPresetKind.Radio);
    var radio_orig: f64[10] = [0.0; 10];
    for i in 0..10 { radio_orig[i] = r.bands[i].gain_db; }
    r.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic31);
    r.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic10);
    for i in 0..10 {
        assert(approx_eq(r.bands[i].gain_db, radio_orig[i], 1e-5));
    }

    // 2. Entering Parametric from Graphic without saved_param seeds 5 representative stages matching tonal shape.
    r.load_preset(kometa_dsp::EqPresetKind.BassBoost);
    r.switch_mode_preserve_curve(kometa_dsp::EqMode.Parametric);
    assert(r.mode == kometa_dsp::EqMode.Parametric && r.band_count == 5);
    assert(r.bands[0].kind == kometa_dsp::BiquadKind.LowShelf);
    assert(r.bands[4].kind == kometa_dsp::BiquadKind.HighShelf);
    assert(r.preamp_db <= 0.0 && eval_grid_peak_db(r) <= 0.05);
    let p2: f32[2] = [63.0, 1000.0];
    var m2:  f32[2] = [0.0; 2];
    var ph2: f32[2] = [0.0; 2];
    let _ = r.eval_response(p2[..], m2[..], ph2[..]);
    assert(m2[0] > m2[1] + 4.5);

    // 3. Parametric -> Graphic10 -> Graphic15 -> Parametric preserves custom Parametric snapshot AND samples curve into Graphic.
    var rp = kometa_dsp::EqualizerRack { .. };
    assert(rp.init(48000.0, kometa_dsp::EqMode.Parametric));
    rp.set_preamp(-2.0);
    assert(rp.add_band(kometa_dsp::EqBand {
        kind: kometa_dsp::BiquadKind.LowShelf, freq_hz: 120.0, q: 0.707, gain_db: 5.0, ..
    }) == 0);
    assert(rp.add_band(kometa_dsp::EqBand {
        kind: kometa_dsp::BiquadKind.Peaking, freq_hz: 4000.0, q: 1.4, gain_db: -3.5, ..
    }) == 1);

    rp.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic10);
    assert(rp.mode == kometa_dsp::EqMode.Graphic10 && rp.band_count == 10);
    assert(rp.bands[1].gain_db > 3.0);
    assert(rp.bands[7].gain_db < -2.5);
    assert(rp.preamp_db <= 0.0 && eval_grid_peak_db(rp) <= 0.05);

    rp.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic15);
    assert(rp.mode == kometa_dsp::EqMode.Graphic15 && rp.band_count == 15);
    assert(rp.bands[2].gain_db > 3.0);

    rp.switch_mode_preserve_curve(kometa_dsp::EqMode.Parametric);
    assert(rp.mode == kometa_dsp::EqMode.Parametric && rp.band_count == 2);
    assert(approx_eq(rp.preamp_db, -2.0, 1e-6));
    assert(approx_eq(rp.bands[0].freq_hz, 120.0, 1e-4) && approx_eq(rp.bands[0].gain_db, 5.0, 1e-6));
    assert(approx_eq(rp.bands[1].freq_hz, 4000.0, 1e-4) && approx_eq(rp.bands[1].gain_db, -3.5, 1e-6));

    // Self-transition is a safe no-op, and 8000 Hz Graphic31 -> Graphic15 -> Parametric respects Nyquist.
    rp.switch_mode_preserve_curve(kometa_dsp::EqMode.Parametric);
    assert(rp.band_count == 2 && approx_eq(rp.bands[0].gain_db, 5.0, 1e-6));

    var r8k = kometa_dsp::EqualizerRack { .. };
    assert(r8k.init(8000.0, kometa_dsp::EqMode.Graphic31));
    r8k.load_preset(kometa_dsp::EqPresetKind.Warm);
    assert(!r8k.bands[30].enabled && approx_eq(r8k.bands[30].gain_db, 0.0, 1e-6));
    r8k.switch_mode_preserve_curve(kometa_dsp::EqMode.Graphic15);
    assert(r8k.valid[0] && !r8k.valid[14]);
    r8k.switch_mode_preserve_curve(kometa_dsp::EqMode.Parametric);
    assert(r8k.mode == kometa_dsp::EqMode.Parametric && r8k.band_count == 5);
    assert(r8k.valid[0] && !r8k.valid[4]);
    assert(eval_grid_peak_db(r8k) <= 0.05);
}

fn test_safe_preset_preamp_headroom() {
    var r = kometa_dsp::EqualizerRack { .. };
    assert(r.init(48000.0, kometa_dsp::EqMode.Parametric));
    assert(approx_eq(r.safe_preset_preamp_db(), 0.0, 1e-9));

    // Cut-only EQ needs no negative trim.
    assert(r.add_band(kometa_dsp::EqBand {
        kind: kometa_dsp::BiquadKind.Peaking, freq_hz: 1000.0, q: 1.0, gain_db: -6.0, ..
    }) == 0);
    assert(approx_eq(r.safe_preset_preamp_db(), 0.0, 1e-9));

    // Strong midrange boost applies peak headroom plus mild perceptual trim.
    assert(r.set_band(0, kometa_dsp::EqBand {
        kind: kometa_dsp::BiquadKind.Peaking, freq_hz: 1500.0, q: 0.7, gain_db: 6.0, ..
    }));
    let rec = r.recommended_preamp_db();
    let safe = r.safe_preset_preamp_db();
    assert(rec <= -5.9 && safe < rec);

    assert(r.set_band(0, kometa_dsp::EqBand {
        kind: kometa_dsp::BiquadKind.Peaking, freq_hz: 2000.0, q: 0.6, gain_db: 4.0, ..
    }));
    let rec2 = r.recommended_preamp_db();
    let safe2 = r.safe_preset_preamp_db();
    assert(rec2 <= -3.9 && safe2 <= rec2 - 1.0);

    // Narrow high-Q peak boost still guarantees full peak headroom.
    assert(r.set_band(0, kometa_dsp::EqBand {
        kind: kometa_dsp::BiquadKind.Peaking, freq_hz: 1137.0, q: 30.0, gain_db: 12.0, ..
    }));
    assert(r.safe_preset_preamp_db() <= r.recommended_preamp_db() && r.safe_preset_preamp_db() <= -11.5);
}

fn main() {
    test_modes_and_presets();
    test_flat_in_mode_and_parametric_preservation();
    test_parametric_response_and_processing();
    test_apo_config_roundtrip_and_malformed();
    test_split_channel_eval_precision_low_sr_and_narrow_q();
    test_presets_across_all_modes();
    test_switch_mode_preserve_curve();
    test_safe_preset_preamp_headroom();
    print("dsp eq tests ok\n");
}
