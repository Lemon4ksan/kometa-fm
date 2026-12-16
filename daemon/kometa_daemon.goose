// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Background headless kometa-d audio player daemon subsystems.
namespace kometa_daemon;

import std;
import os;
import json;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import smtc from "github.com/Lemon4ksan/goose-smtc@v0.1.0";
import kometa from "..";
import audio from "github.com/Lemon4ksan/goose-audio@v0.1.0";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

import .storage;
import .dvr;
import .ingest;
import .sources;
import .engine;
import .smtc_sync;
import .hub;
import .runner;
