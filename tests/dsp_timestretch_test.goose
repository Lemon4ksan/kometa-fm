// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp timestretch tests ok
import std;
import kometa_dsp from "..";

fn approx_f64(a: f64, b: f64, tol: f64) -> bool {
    let d = a - b;
    return (if d < 0.0 { -d } else { d }) <= tol;
}

fn estimate_freq_hz(interleaved: const f32[:], frames: i64, sample_rate: f64) -> f64 {
    var crossings: i64 = 0;
    var first_idx: i64 = -1;
    var last_idx:  i64 = -1;
    for f in 1..frames {
        let prev = interleaved[(f - 1) * 2];
        let cur = interleaved[f * 2];
        if prev < 0.0 && cur >= 0.0 {
            if first_idx < 0 {
                first_idx = f;
            }
            last_idx = f;
            crossings += 1;
        }
    }
    guard crossings >= 2 && last_idx > first_idx else { return 0.0; }
    let cycles: f64 = crossings - 1;
    return cycles * sample_rate / (last_idx - first_idx);
}

fn check_bounded_finite(buf: const f32[:]) {
    for x in buf {
        assert(kometa_dsp::dsp_is_finite_f32(x));
        assert(x >= -1.0 && x <= 1.0);
    }
}

fn test_passthrough_and_limits() {
    var ts = kometa_dsp::TimeStretchStereo { .. };
    assert(!ts.init(4000, 1.0));
    assert(!ts.init(48000, 0.0));
    assert(ts.init(48000, 1.0));

    var in_buf:  f32[512] = [0.0; 512];
    var out_buf: f32[512] = [0.0; 512];
    for f in 0..256 {
        let s = (0.7 * kometa_dsp::dsp_sin(kometa_dsp::DSP_TAU * 440.0 * f / 48000.0)) as f32;
        in_buf[f * 2] = s;
        in_buf[f * 2 + 1] = -s;
    }

    let consumed, written = ts.process_stereo(in_buf[..], out_buf[..]);
    assert(consumed == 256 && written == 256);
    for i in 0..512 {
        assert(in_buf[i] == out_buf[i]);
    }

    assert(ts.set_rate(0.1));
    assert(approx_f64(ts.rate, 0.25, 1e-6));
    assert(ts.set_rate(10.0));
    assert(approx_f64(ts.rate, 4.0, 1e-6));
}

fn run_stretch_measure(rate: f64, total_in_frames: i64, chunk_frames: i64) -> i64, f64 {
    var ts = kometa_dsp::TimeStretchStereo { .. };
    assert(ts.init(48000, rate));

    var in_chunk:   f32[1024]  = [0.0; 1024];
    var out_chunk:  f32[4096]  = [0.0; 4096];
    var collected:  f32[96000] = [0.0; 96000];
    var col_frames: i64        = 0;
    var sample_idx: i64        = 0;
    let phase_inc = kometa_dsp::DSP_TAU * 440.0 / 48000.0;

    while sample_idx < total_in_frames {
        let n = min(chunk_frames, total_in_frames - sample_idx);
        for f in 0..n {
            let s = (0.6 * kometa_dsp::dsp_sin(sample_idx * phase_inc)) as f32;
            in_chunk[f * 2] = s;
            in_chunk[f * 2 + 1] = s;
            sample_idx += 1;
        }
        var off: i64 = 0;
        while off < n {
            let c, w = ts.process_stereo(in_chunk[off * 2..n * 2], out_chunk[..]);
            assert(c > 0 || w > 0);
            if w > 0 {
                check_bounded_finite(out_chunk[..w * 2]);
                let room = 48000 - col_frames;
                let copy_n = min(w, room);
                for i in 0..copy_n * 2 {
                    collected[col_frames * 2 + i] = out_chunk[i];
                }
                col_frames += copy_n;
            }
            off += c;
        }
    }

    // Skip initial transient window and measure pitch of steady output.
    let skip = min(2048, col_frames / 4);
    let freq = estimate_freq_hz(collected[skip * 2..col_frames * 2], col_frames - skip, 48000.0);
    return col_frames, freq;
}

fn test_pitch_preserving_rates_and_edge_cases() {
    let f_slow, hz_slow = run_stretch_measure(0.5, 16000, 400);
    assert(f_slow > 27000 && f_slow < 36000);
    assert(approx_f64(hz_slow, 440.0, 22.0));

    let f_fast, hz_fast = run_stretch_measure(2.0, 24000, 400);
    assert(f_fast > 9500 && f_fast < 14000);
    assert(approx_f64(hz_fast, 440.0, 22.0));

    // Extreme bounds 0.25x, 4.0x, tiny chunks (< 64 frames), rate sweep across 1.0, and silence.
    var ts = kometa_dsp::TimeStretchStereo { .. };
    assert(ts.init(48000, 0.25));
    var tiny_in:  f32[64]   = [0.0; 64]; // 32 frames
    var out_tiny: f32[1024] = [0.0; 1024];
    for step in 0..400 {
        if step == 150 {
            assert(ts.set_rate(1.0));
        } else if step == 250 {
            assert(ts.set_rate(4.0));
        }
        for f in 0..32 {
            let v: f32 = if step >= 320 {
                0.0
            } else {
                (0.5 * kometa_dsp::dsp_sin((step * 32 + f) * kometa_dsp::DSP_TAU * 330.0 / 48000.0)) as f32
            };
            tiny_in[f * 2] = v;
            tiny_in[f * 2 + 1] = v;
        }
        var off: i64 = 0;
        while off < 32 {
            let c, w = ts.process_stereo(tiny_in[off * 2..64], out_tiny[..]);
            assert(c > 0 || w > 0);
            if w > 0 {
                check_bounded_finite(out_tiny[..w * 2]);
            }
            off += c;
        }
    }

    // Sustained streaming at 4.0x past TS_IN_CAP (12000 frames in 32- and 400-frame chunks) + DC / NaN / 44.1k.
    let f4_400, hz4_400 = run_stretch_measure(4.0, 12000, 400);
    assert(f4_400 > 1800 && f4_400 < 4500);
    assert(approx_f64(hz4_400, 440.0, 25.0));

    let f4_32, hz4_32 = run_stretch_measure(4.0, 12000, 32);
    assert(f4_32 > 1800 && f4_32 < 4500);
    assert(approx_f64(hz4_32, 440.0, 25.0));

    assert(ts.init(44100, 4.0));
    var zero: f32 = 0.0;
    let qnan = zero / zero;
    let pinf = 1.0 / zero;
    var edge_in:  f32[64]   = [0.5; 64];
    var edge_out: f32[1024] = [0.0; 1024];
    edge_in[0] = qnan;
    edge_in[1] = pinf;
    for _ in 0..300 {
        var off: i64 = 0;
        while off < 32 {
            let c, w = ts.process_stereo(edge_in[off * 2..64], edge_out[..]);
            assert(c > 0 || w > 0);
            if w > 0 {
                check_bounded_finite(edge_out[..w * 2]);
            }
            off += c;
        }
        edge_in[0] = 0.5;
        edge_in[1] = 0.5;
    }
}

fn main() {
    test_passthrough_and_limits();
    test_pitch_preserving_rates_and_edge_cases();
    print("dsp timestretch tests ok\n");
}
