// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Standalone Spotify Connect (Soloist) source plugin package (`kometa_source_v1`).
namespace kometa_soloist;

import std;
import os;
import json;
import binary;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

import .soloist_supervisor;
import .soloist_ws;
import .soloist_bridge;
