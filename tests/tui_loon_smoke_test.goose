// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui loon smoke ok
import std;
import os;
import loon from "../vendor/loon";
import etch from "../../goose-etch";
import kometa from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";
import kometa_tui from "../tui";

fn main() {
    assert(kometa_tui::tui_smoke_version() == "kometa-tui/0.1");
    assert(wing_net::tcp_init());

    var eq = kometa_dsp::EqualizerRack { .. };
    eq.init(48000);
    eq.load_preset(kometa_dsp::EqPresetKind.Warm);
    let freqs: f32[2] = [100.0, 1000.0];
    var mag: f32[2] = [0.0; 2];
    var ph:  f32[2] = [0.0; 2];
    let _ = eq.eval_response(freqs[..], mag[..], ph[..]);
    assert(mag[0] > mag[1]);
    let native_opts = loon_native::options();
    assert(native_opts.size.width > 0);

    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    snap.playing = true;

    var frame = loon::Frame { .. };
    var screen = loon::Frame { .. };
    let opts = loon::TerminalOptions { size: loon::TerminalSize { 32, 6 }, .. };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_terminal::draw(sess, screen, frame) { view =>
            let area = loon::panel(view, view.area, " Kometa ");
            loon::text(view, area, area.x, area.y, kometa_tui::tui_smoke_version());
        });
        true
    });
    print("tui loon smoke ok\n");
}
