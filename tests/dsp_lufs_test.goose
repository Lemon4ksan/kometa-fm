// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp lufs tests ok
import std;
import kometa_dsp from "..";

fn approx_eq(a: f64, b: f64, tol: f64) -> bool {
    let diff = if a >= b { a - b } else { b - a };
    return diff <= tol;
}

fn feed_sine_blocks(
    m:           kometa_dsp::LufsMeter&,
    sample_rate: u32,
    freq_hz:     f64,
    amp_l:       f64,
    amp_r:       f64,
    num_blocks:  i64,
) -> kometa_dsp::LufsReading {
    let total_frames = num_blocks * ((sample_rate as i64) / 10);
    let omega = kometa_dsp::DSP_TAU * freq_hz / (sample_rate as f64);
    var chunk:   f32[2048]               = [0.0; 2048];
    var reading: kometa_dsp::LufsReading = kometa_dsp::lufs_current(m);
    var done:    i64                     = 0;

    while done < total_frames {
        let batch = min(1024, total_frames - done);
        for k in 0..batch {
            let s = kometa_dsp::dsp_sin(omega * ((done + k) as f64));
            chunk[2 * k] = (amp_l * s) as f32;
            chunk[2 * k + 1] = (amp_r * s) as f32;
        }
        reading = kometa_dsp::lufs_feed_stereo(m, chunk[0..2 * batch]);
        done += batch;
    }
    return reading;
}

fn feed_silence_blocks(m: kometa_dsp::LufsMeter&, sample_rate: u32, num_blocks: i64) -> kometa_dsp::LufsReading {
    let total_frames = num_blocks * ((sample_rate as i64) / 10);
    var zeros:   f32[2048]               = [0.0; 2048];
    var reading: kometa_dsp::LufsReading = kometa_dsp::lufs_current(m);
    var done:    i64                     = 0;

    while done < total_frames {
        let batch = min(1024, total_frames - done);
        reading = kometa_dsp::lufs_feed_stereo(m, zeros[0..2 * batch]);
        done += batch;
    }
    return reading;
}

fn test_init_validation() {
    assert(kometa_dsp::LUFS_BLOCK_COUNT_3S == 30);
    assert(kometa_dsp::LUFS_MOMENTARY_BLOCKS == 4);
    assert(kometa_dsp::LUFS_FLOOR == -70.0);
    assert(kometa_dsp::LUFS_DEFAULT_TARGET == -16.0);
    assert(kometa_dsp::LUFS_MAX_GAIN_DB == 12.0);
    assert(kometa_dsp::LUFS_MIN_GAIN_DB == -12.0);

    // Reject out-of-range sample rates.
    var bad0, ok0 = kometa_dsp::lufs_init(0);
    assert(!ok0);
    assert(bad0.block_samples == 0);

    let bad_low, ok_low = kometa_dsp::lufs_init(4000);
    assert(!ok_low && bad_low.block_samples == 0);

    let bad_low_edge, ok_low_edge = kometa_dsp::lufs_init(7999);
    assert(!ok_low_edge && bad_low_edge.block_samples == 0);

    let bad_high_edge, ok_high_edge = kometa_dsp::lufs_init(192001);
    assert(!ok_high_edge && bad_high_edge.block_samples == 0);

    let bad_high, ok_high = kometa_dsp::lufs_init(384000);
    assert(!ok_high && bad_high.block_samples == 0);

    // Reject non-finite target_lufs.
    var z: f64 = 0.0;
    let nan_target = z / z;
    let bad_nan, ok_nan = kometa_dsp::lufs_init(48000, nan_target);
    assert(!ok_nan && bad_nan.block_samples == 0);

    // Feeding an uninitialized/invalid meter fails closed without panicking.
    var sample_pair: f32[2] = [0.5, -0.5];
    let bad_read = kometa_dsp::lufs_feed_stereo(bad0, sample_pair);
    assert(!bad_read.valid_momentary && !bad_read.valid_short_term);
    assert(bad_read.momentary_lufs == kometa_dsp::LUFS_FLOOR);

    // Valid sample rates and defaults.
    let m8k, ok8k = kometa_dsp::lufs_init(8000);
    assert(ok8k && m8k.block_samples == 800);

    let m44, ok44 = kometa_dsp::lufs_init(44100, -23.0);
    assert(ok44 && m44.block_samples == 4410 && m44.target_lufs == -23.0);

    var m48, ok48 = kometa_dsp::lufs_init(48000);
    assert(ok48 && m48.block_samples == 4800 && m48.target_lufs == kometa_dsp::LUFS_DEFAULT_TARGET);

    let m192, ok192 = kometa_dsp::lufs_init(192000);
    assert(ok192 && m192.block_samples == 19200);

    // Fresh meter snapshot and empty / trailing-odd slice safety.
    let snap = kometa_dsp::lufs_current(m48);
    assert(!snap.valid_momentary && !snap.valid_short_term);
    assert(snap.momentary_lufs == kometa_dsp::LUFS_FLOOR);
    assert(snap.short_term_lufs == kometa_dsp::LUFS_FLOOR);
    assert(snap.peak_dbfs == kometa_dsp::DSP_DB_FLOOR);
    assert(snap.recommended_gain_db == 0.0);

    var odd_buf: f32[1] = [0.75];
    let r_empty = kometa_dsp::lufs_feed_stereo(m48, odd_buf[0..0]);
    let r_odd = kometa_dsp::lufs_feed_stereo(m48, odd_buf);
    assert(!r_empty.valid_momentary && !r_odd.valid_momentary);
    assert(m48.cur_samples == 0);
}

fn test_bs1770_calibration_48k_and_44k1() {
    // ITU-R BS.1770-4 / EBU Tech 3341 calibration:
    // At 1 kHz, the K-weighting filter has +0.698 dB gain, cancelling the -0.691 offset:
    //   - 0 dBFS peak stereo 1 kHz sine (amp = 1.0)    -> ~0.00 LUFS
    //   - -20 dBFS peak stereo 1 kHz sine (amp = 0.1)  -> ~-20.00 LUFS
    //   - -23 dBFS peak stereo 1 kHz sine (EBU R128)   -> ~-23.00 LUFS
    //   - 0 dBFS peak mono 1 kHz sine (L=1.0, R=0.0)   -> ~-3.01 LUFS

    // 48000 Hz, 0 dBFS peak stereo 1 kHz sine.
    var m48_0, ok1 = kometa_dsp::lufs_init(48000);
    assert(ok1);
    let r48_0 = feed_sine_blocks(m48_0, 48000, 1000.0, 1.0, 1.0, 35);
    assert(r48_0.valid_momentary && r48_0.valid_short_term);
    assert(approx_eq(r48_0.momentary_lufs, 0.0, 0.15));
    assert(approx_eq(r48_0.short_term_lufs, 0.0, 0.15));
    assert(approx_eq(r48_0.peak_dbfs, 0.0, 0.1));

    // 48000 Hz, -20 dBFS peak stereo 1 kHz sine.
    var m48_20, ok2 = kometa_dsp::lufs_init(48000);
    assert(ok2);
    let r48_20 = feed_sine_blocks(m48_20, 48000, 1000.0, 0.1, 0.1, 35);
    assert(r48_20.valid_momentary && r48_20.valid_short_term);
    assert(approx_eq(r48_20.momentary_lufs, -20.0, 0.15));
    assert(approx_eq(r48_20.short_term_lufs, -20.0, 0.15));
    assert(approx_eq(r48_20.peak_dbfs, -20.0, 0.1));

    // 48000 Hz, -23 dBFS peak stereo 1 kHz sine (EBU R128 reference level).
    var m48_23, ok3 = kometa_dsp::lufs_init(48000);
    assert(ok3);
    let amp_m23 = kometa_dsp::dsp_db_to_lin(-23.0);
    let r48_23 = feed_sine_blocks(m48_23, 48000, 1000.0, amp_m23, amp_m23, 35);
    assert(approx_eq(r48_23.short_term_lufs, -23.0, 0.15));

    // 48000 Hz, 0 dBFS mono (left channel only) -> ~-3.01 LUFS.
    var m48_mono, ok4 = kometa_dsp::lufs_init(48000);
    assert(ok4);
    let r48_mono = feed_sine_blocks(m48_mono, 48000, 1000.0, 1.0, 0.0, 35);
    assert(approx_eq(r48_mono.short_term_lufs, -3.01, 0.15));

    // 44100 Hz (bilinear transform), 0 dBFS peak stereo 1 kHz sine.
    var m44_0, ok5 = kometa_dsp::lufs_init(44100);
    assert(ok5);
    let r44_0 = feed_sine_blocks(m44_0, 44100, 1000.0, 1.0, 1.0, 35);
    assert(r44_0.valid_momentary && r44_0.valid_short_term);
    assert(approx_eq(r44_0.momentary_lufs, 0.0, 0.15));
    assert(approx_eq(r44_0.short_term_lufs, 0.0, 0.15));
    assert(approx_eq(r44_0.peak_dbfs, 0.0, 0.1));

    // 44100 Hz (bilinear transform), -20 dBFS peak stereo 1 kHz sine.
    var m44_20, ok6 = kometa_dsp::lufs_init(44100);
    assert(ok6);
    let r44_20 = feed_sine_blocks(m44_20, 44100, 1000.0, 0.1, 0.1, 35);
    assert(r44_20.valid_momentary && r44_20.valid_short_term);
    assert(approx_eq(r44_20.momentary_lufs, -20.0, 0.15));
    assert(approx_eq(r44_20.short_term_lufs, -20.0, 0.15));

    // 96000 Hz (bilinear transform), -20 dBFS peak stereo 1 kHz sine.
    var m96_20, ok7 = kometa_dsp::lufs_init(96000);
    assert(ok7);
    let r96_20 = feed_sine_blocks(m96_20, 96000, 1000.0, 0.1, 0.1, 35);
    assert(approx_eq(r96_20.short_term_lufs, -20.0, 0.15));
}

fn test_k_weighting_frequency_response() {
    // Verify K-weighting shelf boost at 4 kHz and RLB high-pass rolloff at 30 Hz.
    var m1k, ok1 = kometa_dsp::lufs_init(48000);
    var m4k, ok2 = kometa_dsp::lufs_init(48000);
    var m30, ok3 = kometa_dsp::lufs_init(48000);
    assert(ok1 && ok2 && ok3);

    let r1k = feed_sine_blocks(m1k, 48000, 1000.0, 0.1, 0.1, 35);
    let r4k = feed_sine_blocks(m4k, 48000, 4000.0, 0.1, 0.1, 35);
    let r30 = feed_sine_blocks(m30, 48000, 30.0, 0.1, 0.1, 35);

    // Stage 1 (+4 dB high-shelf at 1682 Hz) boosts 4 kHz by ~+3.2 dB over 1 kHz.
    assert(r4k.short_term_lufs > r1k.short_term_lufs + 2.5);
    assert(r4k.short_term_lufs < r1k.short_term_lufs + 4.0);

    // Stage 2 (38 Hz RLB high-pass) attenuates 30 Hz by ~9 dB relative to 1 kHz.
    assert(r30.short_term_lufs < r1k.short_term_lufs - 6.0);
    assert(r30.short_term_lufs > r1k.short_term_lufs - 12.0);
}

fn test_window_validity_progression() {
    var m, ok = kometa_dsp::lufs_init(48000);
    assert(ok);

    // 300 ms (3 blocks): neither window valid yet.
    let r3 = feed_sine_blocks(m, 48000, 1000.0, 0.1, 0.1, 3);
    assert(!r3.valid_momentary && !r3.valid_short_term);

    // 400 ms (4 blocks): Momentary becomes valid, Short-Term still invalid.
    let r4 = feed_sine_blocks(m, 48000, 1000.0, 0.1, 0.1, 1);
    assert(r4.valid_momentary && !r4.valid_short_term);
    assert(approx_eq(r4.momentary_lufs, -20.0, 0.3));

    // 2900 ms (29 blocks): Short-Term still invalid.
    let r29 = feed_sine_blocks(m, 48000, 1000.0, 0.1, 0.1, 25);
    assert(r29.valid_momentary && !r29.valid_short_term);

    // 3000 ms (30 blocks): Both windows valid.
    let r30 = feed_sine_blocks(m, 48000, 1000.0, 0.1, 0.1, 1);
    assert(r30.valid_momentary && r30.valid_short_term);
    assert(approx_eq(r30.short_term_lufs, -20.0, 0.2));
}

fn test_silence_and_noise_gate() {
    // Pure silence -> LUFS_FLOOR and recommended_gain_db stays 0.0 (no boost).
    var m_sil, ok1 = kometa_dsp::lufs_init(48000);
    assert(ok1);
    let r_sil = feed_silence_blocks(m_sil, 48000, 40);
    assert(r_sil.valid_momentary && r_sil.valid_short_term);
    assert(r_sil.momentary_lufs == kometa_dsp::LUFS_FLOOR);
    assert(r_sil.short_term_lufs == kometa_dsp::LUFS_FLOOR);
    assert(r_sil.peak_dbfs == kometa_dsp::DSP_DB_FLOOR);
    assert(approx_eq(r_sil.recommended_gain_db, 0.0, 0.01));

    // Sub-gate noise floor (-60 LUFS < -55 LUFS gate) -> must NOT boost by +12 dB.
    var m_noise, ok2 = kometa_dsp::lufs_init(48000);
    assert(ok2);
    let r_noise = feed_sine_blocks(m_noise, 48000, 1000.0, 0.001, 0.001, 40);
    assert(r_noise.valid_short_term);
    assert(approx_eq(r_noise.short_term_lufs, -60.0, 0.25));
    assert(approx_eq(r_noise.recommended_gain_db, 0.0, 0.05));
}

fn test_auto_gain_station_leveling_and_clamping() {
    // Loud station (-9 LUFS) with default -16 LUFS target -> ~-7 dB attenuation.
    var m_loud, ok1 = kometa_dsp::lufs_init(48000, -16.0);
    assert(ok1);
    let amp_m9 = kometa_dsp::dsp_db_to_lin(-9.0);
    let r_loud = feed_sine_blocks(m_loud, 48000, 1000.0, amp_m9, amp_m9, 45);
    assert(approx_eq(r_loud.short_term_lufs, -9.0, 0.2));
    assert(r_loud.recommended_gain_db < 0.0);
    assert(approx_eq(r_loud.recommended_gain_db, -7.0, 0.35));

    // Quiet station (-24 LUFS) with default -16 LUFS target -> ~+8 dB boost.
    var m_quiet, ok2 = kometa_dsp::lufs_init(48000, -16.0);
    assert(ok2);
    let amp_m24 = kometa_dsp::dsp_db_to_lin(-24.0);
    let r_quiet = feed_sine_blocks(m_quiet, 48000, 1000.0, amp_m24, amp_m24, 55);
    assert(approx_eq(r_quiet.short_term_lufs, -24.0, 0.2));
    assert(r_quiet.recommended_gain_db > 0.0);
    assert(approx_eq(r_quiet.recommended_gain_db, 8.0, 0.35));

    // Asymmetric ballistics: 1.0 s of loud (-9 LUFS, desired -7 dB) attenuates faster
    // than 1.0 s of quiet (-23 LUFS, desired +7 dB) boosts.
    var m_fast, ok3 = kometa_dsp::lufs_init(48000, -16.0);
    var m_slow, ok4 = kometa_dsp::lufs_init(48000, -16.0);
    assert(ok3 && ok4);
    let amp_m23 = kometa_dsp::dsp_db_to_lin(-23.0);
    let r_fast = feed_sine_blocks(m_fast, 48000, 1000.0, amp_m9, amp_m9, 10);
    let r_slow = feed_sine_blocks(m_slow, 48000, 1000.0, amp_m23, amp_m23, 10);
    assert(r_fast.recommended_gain_db < 0.0 && r_slow.recommended_gain_db > 0.0);
    assert(-r_fast.recommended_gain_db > r_slow.recommended_gain_db);

    // Extreme loud signal (+20 LUFS) clamps within [LUFS_MIN_GAIN_DB, LUFS_MAX_GAIN_DB].
    var m_hi, ok5 = kometa_dsp::lufs_init(48000, -16.0);
    assert(ok5);
    let r_hi = feed_sine_blocks(m_hi, 48000, 1000.0, 10.0, 10.0, 45);
    assert(r_hi.recommended_gain_db >= kometa_dsp::LUFS_MIN_GAIN_DB);
    assert(r_hi.recommended_gain_db <= -11.5);

    // Extreme quiet active signal (-40 LUFS, above -55 LUFS gate) clamps at +12 dB.
    var m_lo, ok6 = kometa_dsp::lufs_init(48000, -16.0);
    assert(ok6);
    let r_lo = feed_sine_blocks(m_lo, 48000, 1000.0, 0.01, 0.01, 60);
    assert(r_lo.recommended_gain_db <= kometa_dsp::LUFS_MAX_GAIN_DB);
    assert(r_lo.recommended_gain_db >= 11.5);
}

fn test_reset_and_nan_safety() {
    var m, ok = kometa_dsp::lufs_init(48000, -18.0);
    assert(ok);

    // Populate meter with a loud signal, then reset.
    let r_before = feed_sine_blocks(m, 48000, 1000.0, 1.0, 1.0, 35);
    assert(r_before.valid_short_term);
    assert(r_before.recommended_gain_db < -10.0);

    kometa_dsp::lufs_reset(m);
    assert(m.sample_rate == 48000);
    assert(m.block_samples == 4800);
    assert(m.target_lufs == -18.0);
    assert(m.blocks_filled == 0 && m.ring_pos == 0 && m.cur_samples == 0);

    let r_clean = kometa_dsp::lufs_current(m);
    assert(!r_clean.valid_momentary && !r_clean.valid_short_term);
    assert(r_clean.momentary_lufs == kometa_dsp::LUFS_FLOOR);
    assert(r_clean.short_term_lufs == kometa_dsp::LUFS_FLOOR);
    assert(r_clean.peak_dbfs == kometa_dsp::DSP_DB_FLOOR);
    assert(r_clean.recommended_gain_db == 0.0);

    // Verify filter coefficients survived reset by measuring a clean -20 dBFS sine.
    let r_after = feed_sine_blocks(m, 48000, 1000.0, 0.1, 0.1, 35);
    assert(approx_eq(r_after.short_term_lufs, -20.0, 0.15));

    // Inject NaN, +Inf, -Inf samples and confirm meter stays finite and unpoisoned.
    var z:   f32 = 0.0;
    var one: f32 = 1.0;
    let nan_s:   f32 = z / z;
    let pos_inf: f32 = one / z;
    let neg_inf: f32 = -one / z;

    var poison: f32[8] = [nan_s, pos_inf, neg_inf, nan_s, 0.25, nan_s, pos_inf, -0.25];
    let r_poison = kometa_dsp::lufs_feed_stereo(m, poison);
    assert(kometa_dsp::dsp_is_finite(r_poison.momentary_lufs));
    assert(kometa_dsp::dsp_is_finite(r_poison.short_term_lufs));
    assert(kometa_dsp::dsp_is_finite(r_poison.peak_dbfs));
    assert(kometa_dsp::dsp_is_finite(r_poison.recommended_gain_db));

    // Subsequent clean signal still measures accurately after NaN/Inf injection.
    let r_rec = feed_sine_blocks(m, 48000, 1000.0, 0.1, 0.1, 35);
    assert(kometa_dsp::dsp_is_finite(r_rec.short_term_lufs));
    assert(approx_eq(r_rec.short_term_lufs, -20.0, 0.15));
}

fn main() {
    test_init_validation();
    test_bs1770_calibration_48k_and_44k1();
    test_k_weighting_frequency_response();
    test_window_validity_progression();
    test_silence_and_noise_gate();
    test_auto_gain_station_leveling_and_clamping();
    test_reset_and_nan_safety();
    print("dsp lufs tests ok\n");
}
