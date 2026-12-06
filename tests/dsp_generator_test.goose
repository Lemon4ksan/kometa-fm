// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: dsp generator tests ok
import std;
import kometa_dsp from "..";

fn approx_f64(a: f64, b: f64, tol: f64) -> bool {
    let d = a - b;
    return (if d < 0.0 { -d } else { d }) <= tol;
}

fn check_bounded_stereo(buf: const f32[:]) {
    for x in buf {
        assert(kometa_dsp::dsp_is_finite_f32(x));
        assert(x >= -1.0 && x <= 1.0);
    }
    let frames = buf.len / 2;
    for f in 0..frames {
        assert(buf[f * 2] == buf[f * 2 + 1]);
    }
}

fn count_zero_crossings(buf: const f32[:], frames: i64) -> i64 {
    var cnt: i64 = 0;
    for f in 1..frames {
        if buf[(f - 1) * 2] < 0.0 && buf[f * 2] >= 0.0 {
            cnt += 1;
        }
    }
    return cnt;
}

fn test_sine_and_sweep() {
    var g = kometa_dsp::SignalGenerator { .. };
    assert(!g.init(kometa_dsp::GeneratorWave.Sine, 4000, 1000.0, 0.5));
    assert(!g.init(kometa_dsp::GeneratorWave.Sine, 48000, 25000.0, 0.5));
    assert(g.init(kometa_dsp::GeneratorWave.Sine, 48000, 1000.0, 0.5));

    var buf: f32[9600] = [0.0; 9600]; // 4800 frames = 0.1 s = 100 cycles at 1 kHz
    g.fill_stereo(buf[..]);
    check_bounded_stereo(buf[..]);

    var peak: f32 = 0.0;
    for x in buf {
        let ax = if x < 0.0 { -x } else { x };
        if ax > peak { peak = ax; }
    }
    assert(approx_f64(peak, 0.5, 0.01));
    let zc = count_zero_crossings(buf[..], 4800);
    assert(zc >= 99 && zc <= 101);

    // LogSweep must increase instantaneous frequency smoothly across consecutive blocks.
    assert(g.init(kometa_dsp::GeneratorWave.LogSweep, 48000, 20.0, 0.4));
    var early: f32[9600] = [0.0; 9600];
    var late:  f32[9600] = [0.0; 9600];
    g.fill_stereo(early[..]);
    for _ in 0..35 {
        g.fill_stereo(buf[..]);
    }
    g.fill_stereo(late[..]);
    check_bounded_stereo(early[..]);
    check_bounded_stereo(late[..]);
    assert(count_zero_crossings(late[..], 4800) > count_zero_crossings(early[..], 4800) * 10);

    // Default freq_hz = 1000.0 LogSweep must still sweep up into multi-kHz range (not cap at 400 Hz).
    assert(g.init(kometa_dsp::GeneratorWave.LogSweep, 48000));
    for _ in 0..45 {
        g.fill_stereo(buf[..]);
    }
    g.fill_stereo(late[..]);
    check_bounded_stereo(late[..]);
    assert(count_zero_crossings(late[..], 4800) > 800);
}

fn test_noise_determinism() {
    var w1 = kometa_dsp::SignalGenerator { .. };
    var w2 = kometa_dsp::SignalGenerator { .. };
    assert(w1.init(kometa_dsp::GeneratorWave.WhiteNoise, 48000, 1000.0, 0.5));
    assert(w2.init(kometa_dsp::GeneratorWave.WhiteNoise, 48000, 1000.0, 0.5));

    var b1: f32[1024] = [0.0; 1024];
    var b2: f32[1024] = [0.0; 1024];
    w1.fill_stereo(b1[..]);
    w2.fill_stereo(b2[..]);
    check_bounded_stereo(b1[..]);
    for i in 0..1024 {
        assert(b1[i] == b2[i]);
    }

    var p1 = kometa_dsp::SignalGenerator { .. };
    var p2 = kometa_dsp::SignalGenerator { .. };
    assert(p1.init(kometa_dsp::GeneratorWave.PinkNoise, 48000, 1000.0, 0.5));
    assert(p2.init(kometa_dsp::GeneratorWave.PinkNoise, 48000, 1000.0, 0.5));
    p1.fill_stereo(b1[..]);
    p2.fill_stereo(b2[..]);
    check_bounded_stereo(b1[..]);
    var non_zero: i64 = 0;
    for i in 0..1024 {
        assert(b1[i] == b2[i]);
        if b1[i] != 0.0 { non_zero += 1; }
    }
    assert(non_zero > 900);
}

fn main() {
    test_sine_and_sweep();
    test_noise_determinism();
    print("dsp generator tests ok\n");
}
