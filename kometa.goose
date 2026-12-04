// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// kometa-fm: zero-allocation live radio time-machine and reusable pure-Goose media primitives.
namespace kometa;

import std;

import media.cp1251;
import media.icy;
import media.frame_sync;
import media.m3u8;
import media.id3v2;
import media.ogg;

const VERSION: const u8[:] = "0.1.0";

// Returns the current semantic version string of kometa.
fn version() -> const u8[:] {
    return VERSION;
}
