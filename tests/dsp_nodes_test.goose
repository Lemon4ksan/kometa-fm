// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp nodes tests ok
import std;
import kometa_dsp from "..";

var g_wide_plan = kometa_dsp::FftWidePlan { .. };
var g_wide_ws = kometa_dsp::FftWideWorkspace { .. };
var g_delay_mono = kometa_dsp::DelayLine { .. };
var g_delay_stereo = kometa_dsp::StereoDelayLine { .. };

inline fn abs_f64(x: f64) -> f64 {
    return if x < 0.0 { -x } else { x };
}

inline fn abs_f32(x: f32) -> f32 {
    return if x < 0.0 { -x } else { x };
}

inline fn near_f64(a: f64, b: f64, tol: f64) -> bool {
    return abs_f64(a - b) <= tol;
}

inline fn near_f32(a: f32, b: f32, tol: f32) -> bool {
    return abs_f32(a - b) <= tol;
}

fn fill_sine(buf: f32[:], freq_hz: f64, sample_rate: f64, amp: f64) {
    for i in 0..buf.len {
        let phase = kometa_dsp::DSP_TAU * freq_hz * i / sample_rate;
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

fn measure_sine_rms(buf: const f32[:]) -> f64 {
    var sq: f64 = 0.0;
    for s in buf {
        let sd: f64 = s;
        sq += sd * sd;
    }
    return kometa_dsp::dsp_sqrt(sq / buf.len);
}

fn test_wide_fft_range_and_compat() {
    // Legacy FftPlan backward-compatibility: 32 and 4096 stay rejected.
    var legacy = kometa_dsp::FftPlan {};
    assert(!legacy.init(32));
    assert(!legacy.init(4096));
    assert(legacy.init(64));

    // Uninitialized wide plan rejected.
    var tiny: f32[32] = [0.0; 32];
    assert(!g_wide_plan.execute_inplace(g_wide_ws.re, g_wide_ws.im));
    let u_bins, u_ok = g_wide_plan.analyze_pcm(g_wide_ws, tiny);
    assert(!u_ok && u_bins == 0);

    // Invalid wide sizes rejected.
    const bad_sizes: i64[7] = [0, -32, 16, 48, 1000, 32767, 65536];
    for sz in bad_sizes {
        assert(!g_wide_plan.init(sz));
        assert(g_wide_plan.size == 0);
        assert(!g_wide_plan.initialized);
    }

    // Exact 32-point DFT verification (impulse, DC, cosine bin k=3).
    assert(g_wide_plan.init(32, kometa_dsp::FftWindowKind.Hann));
    assert(g_wide_plan.size == 32 && g_wide_plan.log2_size == 5);
    assert(near_f32(g_wide_plan.window[0], 0.0, 1e-5));
    assert(near_f32(g_wide_plan.window[31], 0.0, 1e-5));
    assert(g_wide_plan.window[16] > 0.99);

    g_wide_ws.reset();
    g_wide_ws.re[0] = 1.0;
    assert(g_wide_plan.execute_inplace(g_wide_ws.re, g_wide_ws.im));
    for k in 0..32 {
        assert(near_f32(g_wide_ws.re[k], 1.0, 1e-5));
        assert(near_f32(g_wide_ws.im[k], 0.0, 1e-5));
    }

    for i in 0..32 {
        let angle = kometa_dsp::DSP_TAU * 3.0 * i / 32.0;
        g_wide_ws.re[i] = kometa_dsp::dsp_cos(angle) as f32;
        g_wide_ws.im[i] = 0.0;
    }
    assert(g_wide_plan.execute_inplace(g_wide_ws.re, g_wide_ws.im));
    for k in 0..32 {
        let exp_re: f32 = if k == 3 || k == 29 { 16.0 } else { 0.0 };
        assert(near_f32(g_wide_ws.re[k], exp_re, 1e-4));
        assert(near_f32(g_wide_ws.im[k], 0.0, 1e-4));
    }

    // 4096-point and 32768-point Blackman analysis on 1000 Hz sine at 48 kHz.
    assert(g_wide_plan.init(4096, kometa_dsp::FftWindowKind.Blackman));
    assert(near_f32(g_wide_plan.window[0], 0.0, 1e-5));
    assert(near_f32(g_wide_plan.window[1024], 0.34, 1e-5));
    assert(near_f32(g_wide_plan.window[2048], 1.0, 1e-5));

    // Re-calling init with identical size & window succeeds cleanly on fast path.
    assert(g_wide_plan.init(4096, kometa_dsp::FftWindowKind.Blackman));

    var pcm4k: f32[4096] = [0.0; 4096];
    fill_sine(pcm4k, 1000.0, 48000.0, 1.0);
    g_wide_ws.reset();
    let b4k, ok4k = g_wide_plan.analyze_pcm(g_wide_ws, pcm4k, 0.0);
    assert(ok4k && b4k == 2049);
    // 1000 * 4096 / 48000 = 85.333 -> peak at bin 85.
    let pk4k = find_peak_index(g_wide_ws.mag_db[0..b4k]);
    assert(pk4k == 85);
    assert(g_wide_ws.mag_db[85] > -1.5 && g_wide_ws.mag_db[85] <= 0.0);
    assert(g_wide_ws.mag_db[10] < -55.0);
    assert(g_wide_ws.mag_db[1500] < -55.0);

    var freq_bytes4k: u8[2048] = [0; 2048];
    assert(kometa_dsp::fft_byte_frequency_data(g_wide_ws.mag_db[0..2048], -100.0, -30.0, freq_bytes4k));
    assert(freq_bytes4k[85] >= 245);
    assert(freq_bytes4k[10] == 0);

    // Full 32768-point FFT verification (1000 Hz at 48 kHz -> bin 683).
    assert(g_wide_plan.init(32768, kometa_dsp::FftWindowKind.Blackman));
    assert(g_wide_plan.size == 32768 && g_wide_plan.log2_size == 15);
    g_wide_ws.reset();
    var pcm32k: f32[32768] = [0.0; 32768];
    fill_sine(pcm32k, 1000.0, 48000.0, 1.0);
    let b32k, ok32k = g_wide_plan.analyze_pcm(g_wide_ws, pcm32k, 0.0);
    assert(ok32k && b32k == 16385);
    let pk32k = find_peak_index(g_wide_ws.mag_db[0..b32k]);
    assert(pk32k == 683);
    assert(g_wide_ws.mag_db[683] > -1.5 && g_wide_ws.mag_db[683] <= 0.0);
    assert(g_wide_ws.mag_db[100] < -60.0);
    assert(g_wide_ws.mag_db[10000] < -60.0);

    var bands: f32[32] = [0.0; 32];
    assert(kometa_dsp::fft_bin_log_bands(g_wide_ws.mag_db[0..b32k], 48000.0, 20.0, 20000.0, bands));
    let bpk = find_peak_index(bands);
    assert(bpk >= 16 && bpk <= 20);
    assert(bands[bpk] > 0.9);

    // Wide FFT sizes 64..16384 initialize cleanly, sanitize NaN/Inf, and support time-domain bytes & smoothing.
    const wide_sizes: i64[8] = [64, 128, 256, 512, 1024, 2048, 8192, 16384];
    for sz in wide_sizes {
        assert(g_wide_plan.init(sz, kometa_dsp::FftWindowKind.Hann));
        assert(g_wide_plan.size == sz);
    }
    assert(g_wide_plan.init(4096, kometa_dsp::FftWindowKind.Blackman));
    g_wide_ws.reset();
    var zero_f32: f32       = 0.0;
    var bad_pcm:  f32[4096] = [0.0; 4096];
    fill_sine(bad_pcm, 1000.0, 48000.0, 0.8);
    bad_pcm[10] = zero_f32 / zero_f32;
    bad_pcm[50] = 1.0 / zero_f32;
    let b_nan, ok_nan = g_wide_plan.analyze_pcm(g_wide_ws, bad_pcm, 0.5);
    assert(ok_nan && b_nan == 2049);
    for k in 0..b_nan {
        assert(kometa_dsp::dsp_is_finite_f32(g_wide_ws.mag_db[k]));
        assert(g_wide_ws.mag_db[k] >= -100.0 && g_wide_ws.mag_db[k] <= 0.0);
    }
    var td_u8: u8[4096] = [0; 4096];
    assert(kometa_dsp::fft_byte_time_domain_data(bad_pcm, td_u8));
    assert(td_u8[10] == 128 && td_u8[50] == 128);
}

fn test_compressor_stereo() {
    var zero_f64: f64 = 0.0;
    let nan_f64 = zero_f64 / zero_f64;

    // Invalid config rejected.
    let _, bad0 = kometa_dsp::compressor_init(kometa_dsp::CompressorConfig { sample_rate: 0.0, .. });
    assert(!bad0);
    let _, bad1 = kometa_dsp::compressor_init(kometa_dsp::CompressorConfig { threshold_db: nan_f64, .. });
    assert(!bad1);

    // Soft-knee gain computer exact math.
    assert(kometa_dsp::compressor_gain_computer_db(-40.0, -24.0, 10.0, 4.0) == 0.0);
    // Above knee: (-10 - (-24)) * (1/4 - 1) = 14 * (-0.75) = -10.5 dB.
    assert(near_f64(kometa_dsp::compressor_gain_computer_db(-10.0, -24.0, 10.0, 4.0), -10.5, 1e-12));
    // Mid-knee at threshold: (-0.75) * (5^2) / 20 = -0.9375 dB.
    assert(near_f64(kometa_dsp::compressor_gain_computer_db(-24.0, -24.0, 10.0, 4.0), -0.9375, 1e-12));
    // Hard knee (knee=0).
    assert(kometa_dsp::compressor_gain_computer_db(-24.0, -24.0, 0.0, 12.0) == 0.0);
    assert(near_f64(kometa_dsp::compressor_gain_computer_db(0.0, -24.0, 0.0, 12.0), -22.0, 1e-12));

    // Steady-state compression on 0 dBFS stereo signal (threshold -24 dB, ratio 12, knee 0).
    var comp, ok = kometa_dsp::compressor_init(
        kometa_dsp::CompressorConfig {
            sample_rate:  48000.0,
            threshold_db: -24.0,
            knee_db:      0.0,
            ratio:        12.0,
            attack_s:     0.002,
            release_s:    0.1,
        },
    );
    assert(ok);
    assert(comp.reduction() == 0.0);

    var pcm_l: f32[4800] = [0.0; 4800];
    var pcm_r: f32[4800] = [0.0; 4800];
    fill_sine(pcm_l, 200.0, 48000.0, 1.0);
    // Keep right channel quiet (-30 dB) to verify stereo-linked gain reduction.
    fill_sine(pcm_r, 200.0, 48000.0, 0.03);
    comp.process_planar(pcm_l, pcm_r);

    let red = comp.reduction();
    assert(red < -20.0 && red >= -22.5);
    let out_rms_l = measure_sine_rms(pcm_l[3840..4800]);
    let out_rms_r = measure_sine_rms(pcm_r[3840..4800]);
    let exp_gain = kometa_dsp::dsp_db_to_lin(red);
    assert(near_f64(out_rms_l, kometa_dsp::DSP_INV_SQRT2 * exp_gain, 0.02));
    assert(near_f64(out_rms_r, 0.03 * kometa_dsp::DSP_INV_SQRT2 * exp_gain, 0.002));

    // Release back toward 0.0 dB during silence.
    var silence: f32[48000] = [0.0; 48000];
    comp.process_mono(silence);
    assert(comp.reduction() > -0.5 && comp.reduction() <= 0.0);

    // Live set_config keeps envelope and reset clears it.
    assert(comp.set_config(kometa_dsp::CompressorConfig { threshold_db: -12.0, ratio: 4.0, .. }));
    comp.reset();
    assert(comp.reduction() == 0.0);

    // NaN/Inf sanitization in process_stereo.
    var zero_f32: f32 = 0.0;
    let nan_f32 = zero_f32 / zero_f32;
    var st_buf: f32[5] = [0.5, nan_f32, -0.5, 0.25, 9.0];
    comp.process_stereo(st_buf);
    for i in 0..4 {
        assert(kometa_dsp::dsp_is_finite_f32(st_buf[i]));
    }
    assert(st_buf[4] == 9.0); // Trailing unpaired sample untouched.

    // Ratio 1.0 applies zero reduction even at 0 dBFS; attack_s=0 engages immediately.
    var comp_r1, ok_r1 = kometa_dsp::compressor_init(
        kometa_dsp::CompressorConfig { threshold_db: -40.0, knee_db: 0.0, ratio: 1.0, attack_s: 0.0, .. },
    );
    assert(ok_r1);
    let y_r1 = comp_r1.process_sample_mono(1.0);
    assert(near_f32(y_r1, 1.0, 1e-6) && comp_r1.reduction() == 0.0);

    var comp_inst, ok_inst = kometa_dsp::compressor_init(
        kometa_dsp::CompressorConfig { threshold_db: -12.0, knee_db: 0.0, ratio: 4.0, attack_s: 0.0, .. },
    );
    assert(ok_inst);
    let y_inst = comp_inst.process_sample_mono(1.0);
    // 12 dB over -12 -> reduction = -9 dB -> gain = 10^(-9/20) ~= 0.354813
    assert(near_f64(comp_inst.reduction(), -9.0, 1e-6));
    assert(near_f32(y_inst, kometa_dsp::dsp_db_to_lin(-9.0) as f32, 1e-5));
}

fn test_delay_lines() {
    // Reject invalid delay initializations.
    assert(!g_delay_mono.init(0.0, 1.0));
    assert(!g_delay_mono.init(48000.0, 0.0));
    assert(!g_delay_mono.init(48000.0, 5.0)); // > DELAY_MAX_USABLE_SAMP / 48000

    // Exact integer sample delay (10 samples at 48 kHz).
    assert(g_delay_mono.init(48000.0, 1.0, kometa_dsp::DelayInterp.Linear));
    var imp: f32[32] = [0.0; 32];
    imp[0] = 1.0;
    let d10 = 10.0 / 48000.0;
    g_delay_mono.process_mono(imp, d10);
    for i in 0..32 {
        let exp: f32 = if i == 10 { 1.0 } else { 0.0 };
        assert(near_f32(imp[i], exp, 1e-6));
    }

    // Zero-delay passthrough.
    g_delay_mono.reset();
    assert(near_f32(g_delay_mono.process_sample(0.75, 0.0), 0.75, 1e-6));

    // Fractional 0.5-sample linear delay on impulse.
    g_delay_mono.reset();
    var imp_lin: f32[8] = [0.0; 8];
    imp_lin[0] = 1.0;
    g_delay_mono.process_mono(imp_lin, 1.5 / 48000.0);
    assert(imp_lin[0] == 0.0);
    assert(near_f32(imp_lin[1], 0.5, 1e-6));
    assert(near_f32(imp_lin[2], 0.5, 1e-6));
    assert(imp_lin[3] == 0.0);

    // Cubic causal interpolation at both int_d == 0 (0.5 samples) and int_d >= 1 (3.5 samples)
    // must match exact cubic polynomial evaluation p(t).
    assert(g_delay_mono.init(1000.0, 0.5, kometa_dsp::DelayInterp.Cubic));
    for n in 0..20 {
        let x:      f64 = n;
        let sample: f32 = (0.002 * x * x * x - 0.03 * x * x + 0.5 * x) as f32;
        let y0 = g_delay_mono.process_sample(sample, 0.0005); // 0.5 samples
        if n >= 6 {
            let td:  f64 = n - 0.5;
            let exp: f32 = (0.002 * td * td * td - 0.03 * td * td + 0.5 * td) as f32;
            assert(near_f32(y0, exp, 5e-4));
        }
    }

    g_delay_mono.reset();
    for n in 0..20 {
        let x:      f64 = n;
        let sample: f32 = (0.002 * x * x * x - 0.03 * x * x + 0.5 * x) as f32;
        let y3 = g_delay_mono.process_sample(sample, 0.0035); // 3.5 samples
        if n >= 8 {
            let td:  f64 = n - 3.5;
            let exp: f32 = (0.002 * td * td * td - 0.03 * td * td + 0.5 * td) as f32;
            assert(near_f32(y3, exp, 5e-3));
        }
    }

    // StereoDelayLine interleaved & planar parity + modulated delay + cubic stereo.
    assert(kometa_dsp::delay_max_seconds(48000.0) > 2.5);
    assert(g_delay_stereo.init(48000.0, 1.0, kometa_dsp::DelayInterp.Linear));
    var sl: f32[16] = [0.0; 16];
    var sr: f32[16] = [0.0; 16];
    sl[0] = 0.8;
    sr[1] = -0.4;
    g_delay_stereo.process_planar(sl, sr, 4.0 / 48000.0);
    assert(near_f32(sl[4], 0.8, 1e-6) && sr[4] == 0.0);
    assert(sl[5] == 0.0 && near_f32(sr[5], -0.4, 1e-6));

    g_delay_stereo.reset();
    var inter_d: f32[17] = [0.0; 17];
    inter_d[0] = 0.5;
    inter_d[1] = -0.25;
    inter_d[16] = 7.0;
    g_delay_stereo.process_stereo(inter_d, 2.0 / 48000.0);
    assert(near_f32(inter_d[4], 0.5, 1e-6) && near_f32(inter_d[5], -0.25, 1e-6));
    assert(inter_d[16] == 7.0);

    assert(g_delay_stereo.init(48000.0, 0.5, kometa_dsp::DelayInterp.Cubic));
    let cl0, cr0 = g_delay_stereo.process_sample_stereo(0.25, -0.5, 0.0);
    assert(near_f32(cl0, 0.25, 1e-6) && near_f32(cr0, -0.5, 1e-6));
    var pm_l: f32[4] = [0.1, 0.2, 0.3, 0.4];
    var pm_r: f32[4] = [-0.1, -0.2, -0.3, -0.4];
    var pm_d: f32[4] = [0.0, 0.0001, 0.0002, 0.0];
    g_delay_stereo.process_planar_modulated(pm_l, pm_r, pm_d);
    for i in 0..4 {
        assert(kometa_dsp::dsp_is_finite_f32(pm_l[i]) && kometa_dsp::dsp_is_finite_f32(pm_r[i]));
    }

    // Clamping out-of-bounds delay and NaN sanitization.
    var mod_d: f32[4] = [0.0, 2.0, -1.0, 0.0];
    var mb:    f32[4] = [0.1, 0.2, 0.3, 0.4];
    g_delay_mono.init(48000.0, 0.5);
    g_delay_mono.process_mono_modulated(mb, mod_d);
    for v in mb {
        assert(kometa_dsp::dsp_is_finite_f32(v));
    }
}

fn test_stereo_panner() {
    // Center mono equal-power: cos(pi/4) = sin(pi/4) = 1/sqrt(2).
    let p_c = kometa_dsp::stereopanner_init(0.0);
    let ml, mr = p_c.pan_mono_sample(1.0);
    assert(near_f32(ml, kometa_dsp::DSP_INV_SQRT2 as f32, 1e-5));
    assert(near_f32(mr, kometa_dsp::DSP_INV_SQRT2 as f32, 1e-5));
    assert(near_f32(ml * ml + mr * mr, 1.0, 1e-5));

    // Center stereo: unity passthrough.
    let sl_c, sr_c = p_c.pan_stereo_sample(0.6, -0.3);
    assert(near_f32(sl_c, 0.6, 1e-6) && near_f32(sr_c, -0.3, 1e-6));

    // Hard left & hard right.
    let p_l = kometa_dsp::stereopanner_init(-1.0);
    let ll, lr = p_l.pan_mono_sample(0.5);
    assert(near_f32(ll, 0.5, 1e-6) && lr == 0.0);
    let sll, slr = p_l.pan_stereo_sample(0.3, 0.4);
    assert(near_f32(sll, 0.7, 1e-6) && slr == 0.0);

    let p_r = kometa_dsp::stereopanner_init(1.0);
    let rl, rr = p_r.pan_mono_sample(0.5);
    assert(rl == 0.0 && near_f32(rr, 0.5, 1e-6));
    let srl, srr = p_r.pan_stereo_sample(0.3, 0.4);
    assert(srl == 0.0 && near_f32(srr, 0.7, 1e-6));

    // Intermediate pan (-0.35) preserves mono power.
    let p_mid = kometa_dsp::stereopanner_init(-0.35);
    let mml, mmr = p_mid.pan_mono_sample(0.8);
    assert(mml > mmr && near_f32(mml * mml + mmr * mmr, 0.64, 1e-5));

    // Clamping and NaN handling.
    var p_clamp = kometa_dsp::stereopanner_init(-5.0);
    assert(p_clamp.pan == -1.0);
    p_clamp.set_pan(5.0);
    assert(p_clamp.pan == 1.0);
    var zero_f64: f64 = 0.0;
    p_clamp.set_pan(zero_f64 / zero_f64);
    assert(p_clamp.pan == 0.0);

    // Modulated pan sweep + stereo batch methods.
    var mono_in: f32[4] = [1.0, 1.0, 1.0, 1.0];
    var pans:    f32[4] = [-1.0, -0.5, 0.5, 1.0];
    var out_l:   f32[4] = [0.0; 4];
    var out_r:   f32[4] = [0.0; 4];
    assert(p_clamp.process_mono_to_stereo_modulated(mono_in, out_l, out_r, pans) == 4);
    assert(near_f32(out_l[0], 1.0, 1e-6) && out_r[0] == 0.0);
    assert(out_l[1] > out_r[1]);
    assert(out_l[2] < out_r[2]);
    assert(out_l[3] == 0.0 && near_f32(out_r[3], 1.0, 1e-6));

    assert(p_c.process_mono_to_stereo(mono_in, out_l, out_r) == 4);
    assert(near_f32(out_l[0], out_r[0], 1e-6));

    var pan_inter: f32[5] = [0.4, 0.6, -0.2, 0.8, 3.0];
    p_l.process_stereo(pan_inter);
    assert(near_f32(pan_inter[0], 1.0, 1e-6) && pan_inter[1] == 0.0);
    assert(near_f32(pan_inter[2], 0.6, 1e-6) && pan_inter[3] == 0.0);
    assert(pan_inter[4] == 3.0);

    var pl_s: f32[4] = [0.5; 4];
    var pr_s: f32[4] = [0.5; 4];
    p_clamp.process_planar_modulated(pl_s, pr_s, pans);
    assert(near_f32(pl_s[0], 1.0, 1e-6) && pr_s[0] == 0.0);
    assert(pl_s[3] == 0.0 && near_f32(pr_s[3], 1.0, 1e-6));
}

fn measure_bin_db(plan: const kometa_dsp::FftPlan&, ws: kometa_dsp::FftWorkspace&, pcm: const f32[:], bin: i64) -> f32 {
    let bins, ok = plan.analyze_pcm(ws, pcm, 0.0);
    assert(ok && bin < bins);
    return ws.mag_db[bin];
}

fn test_waveshaper() {
    var sh = kometa_dsp::waveshaper_init(kometa_dsp::WaveShaperOversample.None);

    // Without curve, passthrough with NaN sanitization.
    var zero_f32: f32    = 0.0;
    var pass_buf: f32[3] = [-0.5, zero_f32 / zero_f32, 0.5];
    sh.process_mono(pass_buf);
    assert(near_f32(pass_buf[0], -0.5, 1e-6) && pass_buf[1] == 0.0 && near_f32(pass_buf[2], 0.5, 1e-6));

    // Curve validation.
    var short_c: f32[1] = [0.0];
    assert(!sh.set_curve(short_c));

    // Exact curve interpolation at knots and endpoints.
    var curve3: f32[3] = [-0.5, 0.25, 0.75];
    assert(sh.set_curve(curve3));
    var pts: f32[5] = [-2.0, -1.0, -0.5, 0.0, 2.0];
    sh.process_mono(pts);
    assert(near_f32(pts[0], -0.5, 1e-6));
    assert(near_f32(pts[1], -0.5, 1e-6));
    assert(near_f32(pts[2], -0.125, 1e-6));
    assert(near_f32(pts[3], 0.25, 1e-6));
    assert(near_f32(pts[4], 0.75, 1e-6));

    // Oversampled unity curve preserves 1 kHz sine RMS cleanly.
    var unity_curve: f32[257] = [0.0; 257];
    for i in 0..257 {
        unity_curve[i] = (i / 128.0 - 1.0) as f32;
    }
    assert(sh.set_curve(unity_curve));
    sh.set_oversample(kometa_dsp::WaveShaperOversample.X2);
    var sine1k: f32[1024] = [0.0; 1024];
    fill_sine(sine1k, 1000.0, 48000.0, 0.8);
    sh.process_mono(sine1k);
    assert(near_f64(measure_sine_rms(sine1k[256..1024]), 0.8 * kometa_dsp::DSP_INV_SQRT2, 0.02));

    // Nonlinear hard-clip cubic curve at 15 kHz: 3*15=45 kHz aliases to 3 kHz (bin 64 in 1024-pt 48 kHz FFT).
    // Verify 2x and 4x oversampling suppress the 3 kHz alias substantially vs oversample=None.
    var clip_curve: f32[257] = [0.0; 257];
    for i in 0..257 {
        let x: f64 = i / 128.0 - 1.0;
        let x3 = x * x * x;
        clip_curve[i] = clamp(2.0 * x3 - x * 0.2, -0.9, 0.9) as f32;
    }
    var fft_p = kometa_dsp::FftPlan {};
    var fft_w = kometa_dsp::FftWorkspace {};
    assert(fft_p.init(1024, kometa_dsp::FftWindowKind.Blackman));

    var tone_none: f32[2048] = [0.0; 2048];
    var tone_x2:   f32[2048] = [0.0; 2048];
    var tone_x4:   f32[2048] = [0.0; 2048];
    fill_sine(tone_none, 15000.0, 48000.0, 0.95);
    fill_sine(tone_x2, 15000.0, 48000.0, 0.95);
    fill_sine(tone_x4, 15000.0, 48000.0, 0.95);

    sh.set_curve(clip_curve);
    sh.set_oversample(kometa_dsp::WaveShaperOversample.None);
    sh.process_mono(tone_none);
    let alias_none = measure_bin_db(fft_p, fft_w, tone_none[1024..2048], 64);

    sh.set_oversample(kometa_dsp::WaveShaperOversample.X2);
    sh.process_mono(tone_x2);
    let alias_x2 = measure_bin_db(fft_p, fft_w, tone_x2[1024..2048], 64);

    sh.set_oversample(kometa_dsp::WaveShaperOversample.X4);
    sh.process_mono(tone_x4);
    let alias_x4 = measure_bin_db(fft_p, fft_w, tone_x4[1024..2048], 64);

    assert(alias_none > -25.0);
    assert(alias_x2 < alias_none - 20.0);
    assert(alias_x4 < alias_none - 20.0);

    // External arbitrary-length curve slice helper (> 4096 samples) works without truncation.
    var big_curve: f32[5001] = [0.0; 5001];
    for i in 0..5001 {
        big_curve[i] = (i / 2500.0 - 1.0) as f32;
    }
    var ext_flt = kometa_dsp::waveshaper_filter_init(kometa_dsp::WaveShaperOversample.None);
    var ext_l: f32[4] = [-0.75, 0.0, 0.25, 0.9];
    var ext_r: f32[4] = [0.75, 0.0, -0.25, -0.9];
    kometa_dsp::waveshaper_process_curve_planar(ext_flt, kometa_dsp::WaveShaperOversample.None, big_curve, ext_l, ext_r);
    assert(near_f32(ext_l[0], -0.75, 1e-4) && near_f32(ext_r[3], -0.9, 1e-4));

    // StereoWaveShaper X2/X4 planar + interleaved + clear_curve.
    sh.set_oversample(kometa_dsp::WaveShaperOversample.X4);
    sh.reset();
    var ws_st: f32[512] = [0.0; 512];
    fill_sine(ws_st, 1000.0, 48000.0, 0.5);
    sh.set_curve(unity_curve);
    sh.process_stereo(ws_st);
    assert(kometa_dsp::dsp_is_finite_f32(ws_st[510]) && kometa_dsp::dsp_is_finite_f32(ws_st[511]));
    sh.clear_curve();
    var raw_x: f32[2] = [0.42, -0.42];
    sh.process_mono(raw_x);
    assert(near_f32(raw_x[0], 0.42, 1e-6) && near_f32(raw_x[1], -0.42, 1e-6));
}

fn test_iir_filter_and_batch_response() {
    // Reject invalid coefficient configurations.
    var empty_c:  f64[0]  = [];
    var ones:     f64[1]  = [1.0];
    var zeros:    f64[2]  = [0.0, 0.0];
    var too_long: f64[22] = [1.0; 22];
    let _, bad_e = kometa_dsp::iir_init(empty_c, ones);
    assert(!bad_e);
    let _, bad_z = kometa_dsp::iir_init(zeros, ones);
    assert(!bad_z);
    let _, bad_a0 = kometa_dsp::iir_init(ones, zeros);
    assert(!bad_a0);
    let _, bad_len = kometa_dsp::iir_init(too_long, ones);
    assert(!bad_len);

    // 2nd-order Butterworth lowpass parity with BiquadCoeffs.
    let fs: f64 = 48000.0;
    let bq, bq_ok = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Lowpass, fs, 1000.0, kometa_dsp::DSP_INV_SQRT2);
    assert(bq_ok);
    var ff2: f64[3] = [bq.b0, bq.b1, bq.b2];
    var fb2: f64[3] = [1.0, bq.a1, bq.a2];
    var iir2, ok2 = kometa_dsp::iir_init(ff2, fb2);
    assert(ok2);

    const test_freqs: f32[5] = [0.0, 250.0, 1000.0, 4000.0, 24000.0];
    var bq_mag:  f32[5] = [0.0; 5];
    var bq_phs:  f32[5] = [0.0; 5];
    var iir_mag: f32[5] = [0.0; 5];
    var iir_phs: f32[5] = [0.0; 5];
    assert(kometa_dsp::biquad_frequency_response_batch(bq, fs, test_freqs, bq_mag, bq_phs));
    assert(iir2.frequency_response_batch(fs, test_freqs, iir_mag, iir_phs));
    for i in 0..5 {
        assert(near_f32(bq_mag[i], iir_mag[i], 1e-5));
        assert(near_f32(bq_phs[i], iir_phs[i], 1e-5));
    }

    // Batch helper writes NaN for out-of-range frequencies.
    const bad_freqs: f32[3] = [-1.0, 1000.0, 25000.0];
    var oob_mag: f32[3] = [0.0; 3];
    var oob_phs: f32[3] = [0.0; 3];
    assert(iir2.frequency_response_batch(fs, bad_freqs, oob_mag, oob_phs));
    assert(!kometa_dsp::dsp_is_finite_f32(oob_mag[0]) && !kometa_dsp::dsp_is_finite_f32(oob_phs[0]));
    assert(kometa_dsp::dsp_is_finite_f32(oob_mag[1]));
    assert(!kometa_dsp::dsp_is_finite_f32(oob_mag[2]) && !kometa_dsp::dsp_is_finite_f32(oob_phs[2]));

    // Time-domain sample parity against BiquadCoeffs.
    var bq_st = kometa_dsp::BiquadState { .. };
    var sig_a: f32[256] = [0.0; 256];
    var sig_b: f32[256] = [0.0; 256];
    fill_sine(sig_a, 750.0, fs, 0.8);
    sig_b.copy_from(sig_a);
    bq.process_mono(bq_st, sig_a);
    iir2.process_mono(sig_b);
    for i in 0..256 {
        assert(near_f32(sig_a[i], sig_b[i], 1e-6));
    }

    // Order-20 (21-tap) FIR moving average / leaky order-20 filter verification.
    var ff21: f64[21] = [1.0 / 21.0; 21];
    var fb21: f64[21] = [0.0; 21];
    fb21[0] = 1.0;
    fb21[20] = -0.1; // Stable pole at |z| = 0.1^(1/20) ~= 0.891
    var iir20, ok20 = kometa_dsp::iir_init(ff21, fb21);
    assert(ok20 && iir20.coeffs.order == 20);

    // Steady-state response of order-20 filter at 1000 Hz matches analytical frequency_response.
    let exp_m20, _ = iir20.frequency_response(fs, 1000.0);
    var buf20: f32[4800] = [0.0; 4800];
    fill_sine(buf20, 1000.0, fs, 1.0);
    iir20.process_mono(buf20);
    let td_rms20 = measure_sine_rms(buf20[3840..4800]);
    assert(near_f64(td_rms20, exp_m20 * kometa_dsp::DSP_INV_SQRT2, 0.005));

    // Stereo independence & NaN recovery on order-20 filter.
    iir20.reset();
    var zero_f32: f32    = 0.0;
    var stereo20: f32[6] = [0.5, 0.0, zero_f32 / zero_f32, 0.0, 0.5, 0.0];
    iir20.process_stereo(stereo20);
    assert(kometa_dsp::dsp_is_finite_f32(stereo20[2]) && kometa_dsp::dsp_is_finite_f32(stereo20[4]));
    assert(stereo20[1] == 0.0 && stereo20[3] == 0.0 && stereo20[5] == 0.0);

    // Corrupted internal state self-heals to 0.0 instead of latching NaN.
    var zero_f64: f64 = 0.0;
    iir20.left.z[0] = zero_f64 / zero_f64;
    let healed = iir20.coeffs.process_sample(iir20.left, 0.5);
    assert(healed == 0.0 && iir20.left.z[0] == 0.0);
    let next_iir = iir20.coeffs.process_sample(iir20.left, 0.5);
    assert(kometa_dsp::dsp_is_finite_f32(next_iir) && next_iir != 0.0);

    // Order-0 pure gain & unnormalized feedback a[0]=2.0 + iir_init_f32 + multi-channel IirState.
    const ff_f32: f32[2] = [1.0, 1.0];
    const fb_f32: f32[1] = [2.0];
    var iir_f32, ok_f32 = kometa_dsp::iir_init_f32(ff_f32, fb_f32);
    assert(ok_f32 && iir_f32.coeffs.order == 1);
    assert(near_f64(iir_f32.coeffs.b[0], 0.5, 1e-6) && near_f64(iir_f32.coeffs.b[1], 0.5, 1e-6));
    var ch_states: kometa_dsp::IirState[4] = [kometa_dsp::IirState { .. }; 4];
    var ch_buf:    f32[4]                  = [1.0, 1.0, 0.0, 0.0];
    iir_f32.coeffs.process_mono(ch_states[2], ch_buf);
    assert(near_f32(ch_buf[0], 0.5, 1e-6) && near_f32(ch_buf[1], 1.0, 1e-6) && near_f32(ch_buf[2], 0.5, 1e-6));

    const ff0: f64[1] = [0.5];
    const fb0: f64[1] = [1.0];
    var iir0, ok0 = kometa_dsp::iir_init(ff0, fb0);
    assert(ok0 && iir0.coeffs.order == 0);
    assert(near_f32(iir0.coeffs.process_sample(iir0.left, 0.8), 0.4, 1e-6));
}

fn test_audioparam_stepper() {
    let fs: f64 = 48000.0;
    let _, bad_ap = kometa_dsp::audioparam_init(0.0, 1.0, 0.0, fs);
    assert(!bad_ap);

    // 1. SetValue + LinearRamp + ExponentialRamp across 128-frame render blocks.
    var ap, ok = kometa_dsp::audioparam_init(0.5, 0.0, 10.0, fs);
    assert(ok);
    assert(ap.set_value_at_time(1.0, 0.0));
    // Linear ramp 1.0 -> 3.0 over [0.0, 0.01s = 480 samples]
    assert(ap.linear_ramp_to_value_at_time(3.0, 0.01));
    // Exponential ramp 3.0 -> 12.0 over [0.01s, 0.02s = 960 samples]
    assert(ap.exponential_ramp_to_value_at_time(12.0, 0.02));
    // Reject invalid 0.0 exponential ramp target.
    assert(!ap.exponential_ramp_to_value_at_time(0.0, 0.03));

    assert(near_f64(ap.value_at(0.005), 2.0, 1e-9));
    // Clamped to max_value=10.0 at t=0.02.
    assert(near_f64(ap.value_at(0.015), 6.0, 1e-6));
    assert(near_f64(ap.value_at(0.02), 10.0, 1e-9));

    // Render 8 blocks of 128 frames (= 1024 samples > 960) and verify sample accuracy.
    var blk: f32[128] = [0.0; 128];
    for b in 0..8 {
        let written = ap.render_block(blk);
        assert(written == 128);
        for i in 0..128 {
            let t = (b * 128 + i) / fs;
            assert(near_f32(blk[i], ap.value_at(t) as f32, 1e-5));
        }
    }
    assert(ap.current_frame == 1024);

    // 2. SetTarget exponential decay.
    ap.reset(0.0);
    assert(ap.set_value_at_time(0.0, 0.0));
    assert(ap.set_target_at_time(1.0, 0.1, 0.05));
    assert(near_f64(ap.value_at(0.05), 0.0, 1e-9));
    // At t = 0.1 + 0.05 (1*tau): 1 - e^-1 ~= 0.6321205588.
    assert(near_f64(ap.value_at(0.15), 0.6321205588, 1e-6));
    // Followed by SetValue at 0.2.
    assert(ap.set_value_at_time(0.25, 0.2));
    assert(near_f64(ap.value_at(0.2), 0.25, 1e-9));

    // 3. ValueCurve + out-of-order insertion + cancel_and_hold_at_time.
    ap.reset(0.0);
    const curve: f32[3] = [0.0, 4.0, 2.0];
    assert(ap.set_value_curve_at_time(curve, 0.1, 0.2)); // [0.1, 0.3]
    assert(ap.set_value_at_time(0.5, 0.0));             // Inserted out-of-order before 0.1
    assert(near_f64(ap.value_at(0.05), 0.5, 1e-9));
    assert(near_f64(ap.value_at(0.15), 2.0, 1e-6));
    assert(near_f64(ap.value_at(0.2), 4.0, 1e-6));
    assert(near_f64(ap.value_at(0.25), 3.0, 1e-6));
    assert(near_f64(ap.value_at(0.35), 2.0, 1e-6));

    // Cancel and hold mid-curve at t = 0.15 (value = 2.0).
    assert(ap.cancel_and_hold_at_time(0.15));
    assert(near_f64(ap.value_at(0.125), 1.0, 1e-6));
    assert(near_f64(ap.value_at(0.15), 2.0, 1e-6));
    assert(near_f64(ap.value_at(0.25), 2.0, 1e-6));

    // Cancel all events >= 0.05 and verify curve compaction allows fresh curve scheduling.
    ap.cancel_scheduled_values(0.05);
    assert(near_f64(ap.value_at(0.25), 0.5, 1e-9));
    assert(ap.curve_used == 0);

    // 4. First-event ramp anchor, exponential opposite-sign fallback, SetTarget tau=0, and render_block_at.
    ap.reset(0.25);
    assert(ap.linear_ramp_to_value_at_time(0.75, 0.1));
    assert(near_f64(ap.value_at(0.05), 0.5, 1e-9));
    assert(ap.cancel_and_hold_at_time(0.05));
    assert(near_f64(ap.value_at(0.1), 0.5, 1e-9));

    var ap_neg, ok_neg = kometa_dsp::audioparam_init(1.0, -10.0, 10.0, fs);
    assert(ok_neg);
    assert(ap_neg.set_value_at_time(1.0, 0.0));
    assert(ap_neg.exponential_ramp_to_value_at_time(-2.0, 0.1));
    assert(near_f64(ap_neg.value_at(0.05), 1.0, 1e-9));
    assert(near_f64(ap_neg.value_at(0.1), -2.0, 1e-9));
    assert(ap_neg.set_target_at_time(5.0, 0.2, 0.0));
    assert(near_f64(ap_neg.value_at(0.2), 5.0, 1e-9));

    var blk_at: f32[128] = [0.0; 128];
    assert(ap_neg.render_block_at(0.2, blk_at) == 128);
    assert(ap_neg.current_frame == 0 && near_f32(blk_at[0], 5.0, 1e-6));

    // 5. Out-of-order multi-curve compaction regression & unclamped ramp slope preservation on cancelAndHold.
    var ap_ooo = kometa_dsp::AudioParamStepper { .. };
    assert(ap_ooo.init(0.0, 0.0, 10.0, fs));
    const c_late:  f32[4] = [1.0, 2.0, 3.0, 4.0];
    const c_early: f32[2] = [5.0, 6.0];
    const c_drop:  f32[2] = [9.0, 9.0];
    assert(ap_ooo.set_value_curve_at_time(c_late, 0.5, 0.3));  // pool [0..4)
    assert(ap_ooo.set_value_curve_at_time(c_early, 0.1, 0.2)); // pool [4..6), sorted to events[0]
    assert(ap_ooo.set_value_curve_at_time(c_drop, 1.0, 0.1));  // pool [6..8), cancelled below
    ap_ooo.cancel_scheduled_values(1.0);
    assert(ap_ooo.curve_used == 6);
    assert(near_f64(ap_ooo.value_at(0.2), 5.5, 1e-6));
    assert(near_f64(ap_ooo.value_at(0.6), 2.0, 1e-6));
    assert(near_f64(ap_ooo.value_at(0.7), 3.0, 1e-6));

    // Also test cancelling the FIRST-allocated curve [0..2) while keeping out-of-order [2..6) and [6..8).
    ap_ooo.reset(0.0);
    assert(ap_ooo.set_value_curve_at_time(c_drop, 1.0, 0.1));   // pool [0..2), cancelled
    assert(ap_ooo.set_value_curve_at_time(c_late, 0.5, 0.3));   // pool [2..6)
    assert(ap_ooo.set_value_curve_at_time(c_early, 0.1, 0.2));  // pool [6..8)
    ap_ooo.cancel_scheduled_values(1.0);
    assert(ap_ooo.curve_used == 6);
    assert(near_f64(ap_ooo.value_at(0.2), 5.5, 1e-6));
    assert(near_f64(ap_ooo.value_at(0.6), 2.0, 1e-6));

    // Ramp truncated above max_value preserves original slope before cancel_time.
    ap_ooo.reset(0.0);
    assert(ap_ooo.set_value_at_time(0.0, 0.0));
    assert(ap_ooo.linear_ramp_to_value_at_time(20.0, 1.0)); // Slope = 20/s; hits max_value=10 at t=0.5
    assert(ap_ooo.cancel_and_hold_at_time(0.8));            // Raw = 16.0, clamped = 10.0
    assert(near_f64(ap_ooo.value_at(0.25), 5.0, 1e-9));     // Must still be 5.0 (not 10/0.8*0.25=3.125!)
    assert(near_f64(ap_ooo.value_at(0.8), 10.0, 1e-9));
}

fn main() {
    test_wide_fft_range_and_compat();
    test_compressor_stereo();
    test_delay_lines();
    test_stereo_panner();
    test_waveshaper();
    test_iir_filter_and_batch_response();
    test_audioparam_stepper();
    print("dsp nodes tests ok\n");
}
