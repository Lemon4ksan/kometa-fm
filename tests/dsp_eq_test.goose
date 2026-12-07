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

    // Restore non-zero Parametric gains, visit Warm/Graphic15/Graphic31, then return to Parametric.
    var b0 = r.bands[0];
    b0.gain_db = 4.5;
    assert(r.set_band(0, b0));
    r.set_preamp(-2.5);
    r.load_preset(kometa_dsp::EqPresetKind.Warm);
    assert(r.mode == kometa_dsp::EqMode.Graphic10 && r.band_count == 10);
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

fn main() {
    test_modes_and_presets();
    test_flat_in_mode_and_parametric_preservation();
    test_parametric_response_and_processing();
    test_apo_config_roundtrip_and_malformed();
    test_split_channel_eval_precision_low_sr_and_narrow_q();
    print("dsp eq tests ok\n");
}
