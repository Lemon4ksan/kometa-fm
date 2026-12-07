// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui views tests ok
import std;
import os;
import loon from "../vendor/loon";
import kometa_dsp from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import kometa_tui from "../tui";

fn seed_demo_model(m: kometa_tui::TuiModel&) {
    kometa_tui::model_init(m);
    m.offline_mode = true;
    var snap = kometa_ipc::DaemonStateSnapshot {
        state_ver:        5,
        playing:          true,
        volume:           0.8,
        playback_rate:    1.0,
        pitch_preserve:   true,
        sample_rate:      48000,
        channels:         2,
        eq_mode:          0,
        eq_band_count:    2,
        queue_count:      2,
        queue_idx:        0,
        queue_window_len: 2,
        ..
    };
    kometa_ipc::ipc_set_text8(snap.title, snap.title_len, "Test FM");
    kometa_ipc::ipc_set_text8(snap.format_name, snap.format_len, "FLAC");
    snap.eq_bands[0] = kometa_ipc::EqBandDto {
        enabled: true, channel: 0, kind: 5, freq_hz: 120.0, q: 1.0, gain_db: 2.0,
    };
    snap.eq_bands[1] = kometa_ipc::EqBandDto {
        enabled: true, channel: 0, kind: 5, freq_hz: 2400.0, q: 1.4, gain_db: -3.0,
    };
    kometa_ipc::ipc_set_text8(snap.queue_items[0].title, snap.queue_items[0].title_len, "Track A");
    kometa_ipc::ipc_set_text8(snap.queue_items[1].uri, snap.queue_items[1].uri_len, "https://radio.test/stream");
    snap.queue_items[1].is_stream = true;
    kometa_tui::model_sync_snapshot(m, snap);

    var vis = kometa_ipc::DaemonVisPacket {
        seq:         7,
        playing:     true,
        l_peak_db:   -6.0,
        r_peak_db:   -6.5,
        l_rms_db:    -14.0,
        r_rms_db:    -14.5,
        lufs_s_db:   -15.2,
        correlation: 0.92,
        band_count:  64,
        scope_len:   64,
        gonio_len:   32,
        ..
    };
    for i in 64 {
        vis.levels_q[i] = ((i * 3) % 240) as u8;
        vis.peaks_q[i] = 220;
        vis.scope_q[i] = (((i % 16) - 8) * 12) as i8;
    }
    for i in 32 {
        vis.gonio_x[i] = (((i % 8) - 4) * 20) as i8;
        vis.gonio_y[i] = (((i % 8) - 4) * 20) as i8;
    }
    m.vis = vis;
}

fn has_cmd(m: const kometa_tui::TuiModel&, k: kometa_ipc::DaemonCmdKind) -> bool {
    let n = min(m.rec_count, 16);
    for i in n {
        if m.rec_cmds[i].kind == k { return true; }
    }
    return false;
}

fn test_responsive_renders() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();

    var f_narrow = loon::Frame { .. };
    assert(loon::begin(f_narrow, 76, 22));
    kometa_tui::tui_paint(m, f_narrow);
    var out: u8[>..] = [];
    loon::snapshot(f_narrow, out);
    assert(find(out[..], "Test FM") >= 0);
    assert(find(out[..], "Parametric") >= 0);
    assert(find(out[..], "Meters") < 0);

    var f_wide = loon::Frame { .. };
    assert(loon::begin(f_wide, 110, 32));
    kometa_tui::tui_paint(m, f_wide);
    loon::snapshot(f_wide, out);
    assert(find(out[..], "Meters") >= 0);
    assert(find(out[..], "LUFS-S") >= 0);
    assert(find(out[..], "Post-EQ") >= 0);

    // View 2: Visualizer Deck (Spectrum + Scope + Goniometer)
    m.screen = kometa_tui::TuiScreen.Visualizer;
    assert(loon::begin(f_wide, 110, 32));
    kometa_tui::tui_paint(m, f_wide);
    loon::snapshot(f_wide, out);
    assert(find(out[..], "Spectrum Analyzer") >= 0);
    assert(find(out[..], "Triggered Oscilloscope") >= 0);
    assert(find(out[..], "Goniometer") >= 0);

    // View 3: Queue & Sources
    m.screen = kometa_tui::TuiScreen.QueueSources;
    assert(loon::begin(f_wide, 110, 32));
    kometa_tui::tui_paint(m, f_wide);
    loon::snapshot(f_wide, out);
    assert(find(out[..], "Queue (2)") >= 0);
    assert(find(out[..], "Track A") >= 0);
    assert(find(out[..], "File Browser") >= 0);

    // Tiny fallback
    var f_tiny = loon::Frame { .. };
    assert(loon::begin(f_tiny, 19, 5));
    kometa_tui::tui_paint(m, f_tiny);
    loon::snapshot(f_tiny, out);
    assert(find(out[..], "Terminal too small") >= 0);
}

fn test_headless_interaction_session() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    let init_mag0 = m.mag_db[15];

    let opts = loon::TerminalOptions { size: loon::TerminalSize { 100, 30 }, .. };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        // Boost band 0 (+1 dB) and quit to assert instantaneous local mag_db recomputation
        assert(loon_test::send(sess, "+q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.mag_db[15] > init_mag0);

    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        // Switch mode -> Graphic10, tab to Vis ('2') + toggle tap ('v'), tab to Queue ('3') + URL input
        assert(loon_test::send(sess, "m2v3\t\thttp://live.fm/a.aac\r\x1b[27u q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });

    assert(m.snap.eq_mode == 1);
    assert(m.snap.vis_tap_pre_eq);
    assert(m.screen == kometa_tui::TuiScreen.QueueSources);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetBand));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetMode));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetVisTapPreEq));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.QueueOpenUri));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.Toggle));
}

fn main() {
    test_responsive_renders();
    test_headless_interaction_session();
    print("tui views tests ok\n");
}
