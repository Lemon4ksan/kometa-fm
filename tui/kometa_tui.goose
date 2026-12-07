// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Headless-testable Loon TUI client (`kometa-tui`) for kometa-d.
namespace kometa_tui;

import std;
import os;
import loon from "../vendor/loon";
import kometa_dsp from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

import .model;
import .client;

fn tui_smoke_version() -> const u8[:] {
    return "kometa-tui/0.1";
}
