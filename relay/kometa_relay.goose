// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Freestanding two-deck streaming relay state machine, SSRF Redirect Fence, and fault simulator.
namespace kometa_relay;

import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

import .ir;
import .uri_guard;
import .step;
import .adapter_m3u8;
import .adapter_icy;
import .adapter_smtc;
import .sim;
