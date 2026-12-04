// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// kometa: zero-allocation live radio time-machine and media primitives for Goose.
namespace kometa;

import std;

const VERSION: const u8[:] = "0.1.0";

// Returns the current semantic version string of kometa.
fn version() -> const u8[:] {
    return VERSION;
}
