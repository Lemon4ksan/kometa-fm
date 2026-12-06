// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// kometa_dsp: freestanding pure-Goose audio DSP package (`x86_64`, `arm64`, and `wasm32`).
namespace kometa_dsp;

import std;

import dsp.math;
import dsp.biquad;
import dsp.lufs;
import dsp.fft;
import dsp.scope;
import dsp.mixer;
import dsp.nodes;
import dsp.eq;
import dsp.timestretch;
import dsp.visualizer;
import dsp.generator;

const DSP_VERSION: const u8[:] = "0.1.0";

// Returns the current semantic version string of kometa_dsp.
fn dsp_version() -> const u8[:] {
    return DSP_VERSION;
}
