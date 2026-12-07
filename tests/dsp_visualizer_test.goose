// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp visualizer tests ok
import std;
import kometa_dsp from "..";

fn approx_f32(a: f32, b: f32, tol: f32) -> bool {
    let d = a - b;
    return (if d < 0.0 { -d } else { d }) <= tol;
}

fn check_snapshot_bounds(s: const kometa_dsp::VisualizerSnapshot&) {
    assert(s.band_count >= 1 && s.band_count <= 128);
    for i in 0..s.band_count {
        assert(kometa_dsp::dsp_is_finite_f32(s.levels[i]));
        assert(kometa_dsp::dsp_is_finite_f32(s.peaks[i]));
        assert(s.levels[i] >= 0.0 && s.levels[i] <= 1.0);
        assert(s.peaks[i] >= 0.0 && s.peaks[i] <= 1.0);
        assert(s.peaks[i] + 1e-5 >= s.levels[i]);
    }
    assert(kometa_dsp::dsp_is_finite_f32(s.correlation));
    assert(s.correlation >= -1.0001 && s.correlation <= 1.0001);
    assert(kometa_dsp::dsp_is_finite_f32(s.balance));
    assert(s.balance >= -1.0001 && s.balance <= 1.0001);
    assert(kometa_dsp::dsp_is_finite_f32(s.l_peak_db) && s.l_peak_db >= -120.0 && s.l_peak_db <= 0.5);
    assert(kometa_dsp::dsp_is_finite_f32(s.r_peak_db) && s.r_peak_db >= -120.0 && s.r_peak_db <= 0.5);
    assert(kometa_dsp::dsp_is_finite_f32(s.l_rms_db) && s.l_rms_db >= -120.0 && s.l_rms_db <= 0.5);
    assert(kometa_dsp::dsp_is_finite_f32(s.r_rms_db) && s.r_rms_db >= -120.0 && s.r_rms_db <= 0.5);
    assert(kometa_dsp::dsp_is_finite_f32(s.l_hold_db) && s.l_hold_db + 1e-4 >= s.l_peak_db);
    assert(kometa_dsp::dsp_is_finite_f32(s.r_hold_db) && s.r_hold_db + 1e-4 >= s.r_peak_db);
    for i in 0..s.scope_len {
        assert(kometa_dsp::dsp_is_finite_f32(s.scope_wave[i]));
        assert(s.scope_wave[i] >= -1.0 && s.scope_wave[i] <= 1.0);
    }
    for i in 0..s.goniometer_len {
        assert(kometa_dsp::dsp_is_finite_f32(s.goniometer_x[i]));
        assert(kometa_dsp::dsp_is_finite_f32(s.goniometer_y[i]));
        assert(s.goniometer_x[i] >= -1.0 && s.goniometer_x[i] <= 1.0);
        assert(s.goniometer_y[i] >= -1.0 && s.goniometer_y[i] <= 1.0);
    }
}

fn test_config_and_phase_correlation() {
    var v = kometa_dsp::VisualizerEngine { .. };
    assert(!v.init(kometa_dsp::VisualizerConfig { band_count: 0, .. }));
    assert(!v.init(kometa_dsp::VisualizerConfig { band_count: 129, .. }));
    assert(v.init(kometa_dsp::VisualizerConfig { band_count: 32, scope_len: 256, goniometer_len: 128, .. }));

    var pcm: f32[4096] = [0.0; 4096]; // 2048 stereo frames
    var snap = kometa_dsp::VisualizerSnapshot { .. };

    // In-phase 1 kHz stereo sine (L == R -> correlation ~= +1.0, peak in ~1 kHz region).
    for f in 0..2048 {
        let s = (0.5 * kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * f / 48000.0)) as f32;
        pcm[f * 2] = s;
        pcm[f * 2 + 1] = s;
    }
    for _ in 0..4 {
        v.feed_stereo(pcm[..], 48000);
        v.step(30.0, snap);
    }
    check_snapshot_bounds(snap);
    assert(snap.correlation > 0.95);
    assert(approx_f32(snap.balance, 0.0, 0.05));
    assert(!snap.clip_l && !snap.clip_r);
    assert(snap.l_peak_db > -7.0 && snap.l_peak_db < -5.5);

    var max_idx: i64 = 0;
    var max_val: f32 = -1.0;
    for b in 0..snap.band_count {
        if snap.levels[b] > max_val {
            max_val = snap.levels[b];
            max_idx = b;
        }
    }
    // 1 kHz over 20 Hz..20 kHz (3 decades) sits around ~56% of log axis (band ~17..19 of 32).
    assert(max_idx >= 15 && max_idx <= 21);
    assert(max_val > 0.7);

    // Out-of-phase L = -R -> correlation drops strongly negative.
    v.reset();
    for f in 0..2048 {
        let s = (0.5 * kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * f / 48000.0)) as f32;
        pcm[f * 2] = s;
        pcm[f * 2 + 1] = -s;
    }
    for _ in 0..4 {
        v.feed_stereo(pcm[..], 48000);
        v.step(30.0, snap);
    }
    check_snapshot_bounds(snap);
    assert(snap.correlation < -0.95);
}

fn test_ballistics_clipping_and_nan_safety() {
    var v = kometa_dsp::VisualizerEngine { .. };
    assert(v.init(kometa_dsp::VisualizerConfig {
        band_count:            16,
        attack_ms:             5.0,
        decay_ms:              50.0,
        peak_hold_duration_ms: 100.0,
        peak_fall_per_sec:     2.0,
        ..
    }));

    var pcm: f32[4096] = [0.0; 4096];
    var snap = kometa_dsp::VisualizerSnapshot { .. };

    // Drive loud 1 kHz signal at full scale -> clip flags must trigger.
    for f in 0..2048 {
        let s = kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * f / 48000.0) as f32;
        pcm[f * 2] = if f == 100 { 1.05 } else { s };
        pcm[f * 2 + 1] = s;
    }
    v.feed_stereo(pcm[..], 48000);
    v.step(20.0, snap);
    check_snapshot_bounds(snap);
    assert(snap.clip_l);

    var peak_band: i64 = 0;
    for b in 0..16 {
        if snap.peaks[b] > snap.peaks[peak_band] { peak_band = b; }
    }
    let initial_peak = snap.peaks[peak_band];
    assert(initial_peak > 0.7);

    // Silence: during hold (<= 100 ms), peak stays high while level decays; after 500 ms, peak falls.
    for i in 0..4096 { pcm[i] = 0.0; }
    v.feed_stereo(pcm[..], 48000);
    v.step(50.0, snap);
    assert(snap.levels[peak_band] < initial_peak);
    assert(approx_f32(snap.peaks[peak_band], initial_peak, 0.05));

    v.feed_stereo(pcm[..], 48000);
    v.step(500.0, snap);
    check_snapshot_bounds(snap);
    assert(snap.peaks[peak_band] < initial_peak - 0.3);

    // Non-finite inputs (NaN / +/-Inf) must be safely sanitized.
    var zero: f32 = 0.0;
    let qnan = zero / zero;
    let pinf = 1.0 / zero;
    pcm[0] = qnan;
    pcm[1] = pinf;
    pcm[2] = -pinf;
    pcm[3] = 0.25;
    v.feed_stereo(pcm[..], 48000);
    v.step(16.0, snap);
    check_snapshot_bounds(snap);

    // Single-sample full-scale spike must trigger both clip_l and 0 dBFS Hold immediately (no 8 ms lag).
    var v_sp = kometa_dsp::VisualizerEngine { .. };
    assert(v_sp.init(kometa_dsp::VisualizerConfig { band_count: 16, .. }));
    var sp_pcm: f32[4096] = [0.0; 4096];
    sp_pcm[200] = 1.0;
    v_sp.feed_stereo(sp_pcm[..], 48000);
    v_sp.step(16.0, snap);
    check_snapshot_bounds(snap);
    assert(snap.clip_l && !snap.clip_r);
    assert(snap.l_hold_db >= -0.05);

    // Extreme band_count = 1 and 128 + dt_ms = 0.
    assert(v.set_config(kometa_dsp::VisualizerConfig { band_count: 1, .. }));
    v.step(0.0, snap);
    check_snapshot_bounds(snap);
    assert(v.set_config(kometa_dsp::VisualizerConfig { band_count: 128, .. }));
    v.step(16.0, snap);
    check_snapshot_bounds(snap);
}

fn main() {
    test_config_and_phase_correlation();
    test_ballistics_clipping_and_nan_safety();
    print("dsp visualizer tests ok\n");
}
