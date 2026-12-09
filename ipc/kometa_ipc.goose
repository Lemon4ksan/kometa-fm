// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Shared wire protocol, VIS1 telemetry codecs, JSON DTOs, and daemon discovery/spawn helpers.
namespace kometa_ipc;

import std;
import os;
import binary;
import json;

import .types;
import .proc;
import .wire;
import .source_plugin;
