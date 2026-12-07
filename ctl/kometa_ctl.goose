// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// One-shot CLI controller library (`kometa-ctl`) talking to `kometa-d` over loopback HTTP.
namespace kometa_ctl;

import std;
import os;
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

import .parse;
import .client;
