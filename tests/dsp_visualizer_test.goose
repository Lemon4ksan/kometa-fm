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
        assert(kometa_dsp::dsp_is_finite_f32(s.levels_l[i]));
        assert(kometa_dsp::dsp_is_finite_f32(s.levels_r[i]));
        assert(kometa_dsp::dsp_is_finite_f32(s.levels_mid[i]));
        assert(kometa_dsp::dsp_is_finite_f32(s.levels_side[i]));
        assert(kometa_dsp::dsp_is_finite_f32(s.peaks[i]));
        assert(s.levels[i] >= 0.0 && s.levels[i] <= 1.0);
        assert(s.levels_l[i] >= 0.0 && s.levels_l[i] <= 1.0);
        assert(s.levels_r[i] >= 0.0 && s.levels_r[i] <= 1.0);
        assert(s.levels_mid[i] >= 0.0 && s.levels_mid[i] <= 1.0);
        assert(s.levels_side[i] >= 0.0 && s.levels_side[i] <= 1.0);
        assert(s.peaks[i] >= 0.0 && s.peaks[i] <= 1.0);
        assert(s.peaks[i] + 1e-5 >= s.levels[i]);
    }
    assert(kometa_dsp::dsp_is_finite_f32(s.bass_energy) && s.bass_energy >= 0.0 && s.bass_energy <= 1.0);
    assert(kometa_dsp::dsp_is_finite_f32(s.mid_energy) && s.mid_energy >= 0.0 && s.mid_energy <= 1.0);
    assert(kometa_dsp::dsp_is_finite_f32(s.high_energy) && s.high_energy >= 0.0 && s.high_energy <= 1.0);
    assert(kometa_dsp::dsp_is_finite_f32(s.beat_pulse) && s.beat_pulse >= 0.0 && s.beat_pulse <= 1.0);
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
        assert(kometa_dsp::dsp_is_finite_f32(s.scope_r[i]));
        assert(s.scope_wave[i] >= -1.0 && s.scope_wave[i] <= 1.0);
        assert(s.scope_r[i] >= -1.0 && s.scope_r[i] <= 1.0);
    }
    assert(s.pcm_len >= 0 && s.pcm_len <= 512);
    for i in 0..s.pcm_len {
        assert(kometa_dsp::dsp_is_finite_f32(s.pcm_l[i]));
        assert(kometa_dsp::dsp_is_finite_f32(s.pcm_r[i]));
        assert(s.pcm_l[i] >= -1.0 && s.pcm_l[i] <= 1.0);
        assert(s.pcm_r[i] >= -1.0 && s.pcm_r[i] <= 1.0);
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
    // Out-of-phase L = -R -> Side spectrum strong, Mono & Mid cancelled, L/R scope inverted.
    var side_peak: f32 = 0.0;
    var mid_peak:  f32 = 0.0;
    for b in 0..snap.band_count {
        if snap.levels_side[b] > side_peak { side_peak = snap.levels_side[b]; }
        if snap.levels_mid[b] > mid_peak { mid_peak = snap.levels_mid[b]; }
    }
    assert(side_peak > 0.1 && side_peak > 0.7);
    assert(mid_peak < 0.05);
    assert(snap.scope_len == 256);
    var scope_diff: f32 = 0.0;
    for i in 0..snap.scope_len {
        let sum = snap.scope_wave[i] + snap.scope_r[i];
        let d = if sum < 0.0 { -sum } else { sum };
        if d > scope_diff { scope_diff = d; }
    }
    assert(scope_diff < 0.01);
}

fn test_goniometer_ms_bands_beat_and_continuous_pcm() {
    var v = kometa_dsp::VisualizerEngine { .. };
    assert(v.init(kometa_dsp::VisualizerConfig { band_count: 32, scope_len: 128, goniometer_len: 64, .. }));
    var snap = kometa_dsp::VisualizerSnapshot { .. };

    // Pure Left (1.0, 0.0) -> studio goniometer_x = (R - L) * inv_sqrt2 < -0.5, goniometer_y > 0.5.
    var left_pcm: f32[512] = [0.0; 512]; // 256 stereo frames
    for f in 0..256 {
        left_pcm[f * 2] = 1.0;
        left_pcm[f * 2 + 1] = 0.0;
    }
    v.feed_stereo(left_pcm[..], 48000);
    v.step(16.0, snap);
    check_snapshot_bounds(snap);
    assert(snap.goniometer_len == 64);
    assert(snap.goniometer_x[0] < -0.5 && snap.goniometer_y[0] > 0.5);

    // Pure Right (0.0, 1.0) -> goniometer_x > 0.5, goniometer_y > 0.5.
    for f in 0..256 {
        left_pcm[f * 2] = 0.0;
        left_pcm[f * 2 + 1] = 1.0;
    }
    v.feed_stereo(left_pcm[..], 48000);
    v.step(16.0, snap);
    check_snapshot_bounds(snap);
    assert(snap.goniometer_x[0] > 0.5 && snap.goniometer_y[0] > 0.5);

    // Left-only 1 kHz tone (full 2048-frame FFT window): levels_l >> levels_r, mid_energy > 0.5, beat_pulse spikes on onset.
    v.reset();
    var full_l: f32[4096] = [0.0; 4096]; // 2048 stereo frames
    for f in 0..2048 {
        let s = (0.5 * kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * f / 48000.0)) as f32;
        full_l[f * 2] = s;
        full_l[f * 2 + 1] = 0.0;
    }
    v.feed_stereo(full_l[..], 48000);
    v.step(16.0, snap);
    check_snapshot_bounds(snap);
    assert(snap.pcm_len == 512);
    var max_l: f32 = 0.0;
    var max_r: f32 = 0.0;
    for b in 0..snap.band_count {
        if snap.levels_l[b] > max_l { max_l = snap.levels_l[b]; }
        if snap.levels_r[b] > max_r { max_r = snap.levels_r[b]; }
    }
    assert(max_l > 0.5 && max_r < 0.05);
    assert(snap.mid_energy > 0.5 && snap.bass_energy < 0.2 && snap.high_energy < 0.2);
    assert(snap.beat_pulse > 0.2);

    // Continuous PCM delta across step() calls: 512-frame chunks emit ~256 downsampled frames without gap; empty step yields 0.
    var chunk: f32[1024] = [0.0; 1024]; // 512 stereo frames -> ~256 downsampled frames @ 24 kHz
    for f in 0..512 {
        let idx = 2048 + f;
        let s = (0.5 * kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 1000.0 * idx / 48000.0)) as f32;
        chunk[f * 2] = s;
        chunk[f * 2 + 1] = -s;
    }
    v.feed_stereo(chunk[..], 48000);
    v.step(16.0, snap);
    check_snapshot_bounds(snap);
    assert(snap.pcm_len >= 240 && snap.pcm_len <= 272);
    var saw_nonzero = false;
    for i in 0..snap.pcm_len {
        if snap.pcm_l[i] > 0.1 || snap.pcm_l[i] < -0.1 {
            saw_nonzero = true;
            assert(approx_f32(snap.pcm_l[i], -snap.pcm_r[i], 1e-4));
        }
    }
    assert(saw_nonzero);

    v.step(16.0, snap);
    assert(snap.pcm_len == 0);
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
    test_goniometer_ms_bands_beat_and_continuous_pcm();
    test_ballistics_clipping_and_nan_safety();
    print("dsp visualizer tests ok\n");
}
