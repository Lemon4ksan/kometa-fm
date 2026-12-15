// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Headless-testable Loon TUI client (`kometa-tui`) for kometa-d.
namespace kometa_tui;

import std;
import os;
import loon from "nicodes/loon@v0.7.1";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";

import .model;
import .themes;
import .marquee;
import .cover_art;
import .ui_kit;
import .vis_layout;
import .vis_plugins;
import .milk_eel;
import .milk_preset;
import .milk_projectm;
import .milk_render;
import .vis_widgets;
import .client;
import .cover_worker;
import .render;
import .views_eq;
import .views_vis;
import .views_queue;
import .views_focus;
import .views_sources;
import .input;
import .app;

fn tui_smoke_version() -> const u8[:] {
    return "kometa-tui/0.1";
}
