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
import gosling from "github.com/anser-web/gosling@v0.1.0";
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
    assert(find(out[..], "LUFS-S  -15.2 dB") >= 0);
    assert(find(out[..], "L   -6.0") >= 0);
    assert(find(out[..], "Corr    +0.92") >= 0);
    assert(find(out[..], "Tap:Post-EQ [v]") >= 0);
    assert(find(out[..], "NORM:OFF") >= 0);
    assert(find(out[..], "dBFS") >= 0);
    assert(find(out[..], "-60") >= 0);
    assert(find(out[..], "-120.0") < 0);
    assert(find(out[..], "0dB") >= 0);

    // Stopped/silent state renders "  --.-" instead of "-120.0" or "-70.0 dB"
    m.snap.playing = false;
    m.vis = kometa_ipc::DaemonVisPacket { .. };
    assert(loon::begin(f_wide, 110, 32));
    kometa_tui::tui_paint(m, f_wide);
    loon::snapshot(f_wide, out);
    assert(find(out[..], "LUFS-S   --.- dB") >= 0);
    assert(find(out[..], "-120.0") < 0);
    m.snap.playing = true;
    seed_demo_model(m);
    assert(find(out[..], "[Warm]") >= 0);

    // Analog VU dial mode renders Soviet scale ticks cleanly
    m.vu_analog = true;
    assert(loon::begin(f_wide, 110, 32));
    kometa_tui::tui_paint(m, f_wide);
    loon::snapshot(f_wide, out);
    assert(find(out[..], "Meters [VU]") >= 0);
    assert(find(out[..], "-60  -12  -3  0") >= 0);
    m.vu_analog = false;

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
        // Global '+' raises Volume even on Tab 1; 'k' raises Parametric Band 0 gain (+1 dB)
        assert(loon_test::send(sess, "+kq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.volume > 0.84);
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

fn test_presets_apo_paste_mouse_and_queue_cmds() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Buttons, paste: true, .. },
        ..
    };

    // Presets overlay blocks tab switch '2', saves non-colliding presets, loads Flat (keeps Parametric)
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "p2ss\rq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.screen == kometa_tui::TuiScreen.EqAnalysis);
    assert(m.presets.count == 2);
    assert(m.snap.eq_mode == 0);
    assert(m.snap.eq_band_count == 2);
    assert(m.snap.eq_bands[0].gain_db == 0.0 && m.snap.eq_bands[1].gain_db == 0.0);

    // Graphic-31 labels render unambiguously ("1.2k", "1.6k", "2.5k")
    var g31 = kometa_dsp::EqualizerRack { .. };
    g31.init(48000);
    g31.set_mode(kometa_dsp::EqMode.Graphic31);
    m.local_eq = g31;
    kometa_tui::tui_widgets_init();
    var fg = loon::Frame { .. };
    assert(loon::begin(fg, 120, 34));
    m.snap.eq_mode = 3;
    m.snap.eq_band_count = 31;
    m.selected_band = 18;
    for i in 31 {
        m.snap.eq_bands[i] = kometa_ipc::EqBandDto { freq_hz: g31.bands[i].freq_hz, q: 4.3, .. };
    }
    kometa_tui::tui_paint(m, fg);
    var gout: u8[>..] = [];
    loon::snapshot(fg, gout);
    assert(find(gout[..], "1.2k") >= 0);
    assert(find(gout[..], "1.6k") >= 0);

    // Multi-line APO paste + Ctrl+S clears active preset, then AutoPreamp ('a'), Phase ('h'), Preamp ('U')
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "A\x1b[200~Preamp: -1.5 dB\nFilter: ON PK Fc 500 Hz Gain 3.0 dB Q 1.2\x1b[201~\x13q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_mode == 0);
    assert(m.snap.eq_band_count == 1);
    assert(m.snap.eq_preset_len == 0);
    assert(m.snap.eq_bands[0].freq_hz > 499.0 && m.snap.eq_bands[0].freq_hz < 501.0);
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "ahUq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.show_phase);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetAutoPreamp));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetPreamp));

    // Direct EQ curve mouse click + wheel gain moves band 0 off 500 Hz, then [Warm] switches to Graphic-10 + VU click
    m.rec_count = 0;
    let init_g0 = m.snap.eq_bands[0].gain_db;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[<0;30;6M\x1b[<64;30;6Mq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    let saved_param_freq = m.snap.eq_bands[0].freq_hz;
    let saved_param_gain = m.snap.eq_bands[0].gain_db;
    assert(saved_param_freq > 50.0 && saved_param_freq < 450.0);

    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[<0;10;18M\x1b[A\x1b[<0;102;4Mq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_mode == 1);
    assert(m.vu_analog);
    assert(m.snap.eq_bands[0].gain_db > 2.5);
    assert(init_g0 != 999.0);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetBand));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqLoadPreset));
    m.vu_analog = false;

    // Clicking mode pill (63,18) -> Graphic-15, (63,18) -> Graphic-31, header EQ badge (6,4) -> Parametric restores saved band
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[<0;63;18M\x1b[<0;63;18M\x1b[<0;6;4Mq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_mode == 0);
    assert(m.snap.eq_band_count == 1);
    assert(m.snap.eq_bands[0].freq_hz > saved_param_freq - 0.1 && m.snap.eq_bands[0].freq_hz < saved_param_freq + 0.1);
    assert(m.snap.eq_bands[0].gain_db > saved_param_gain - 0.1 && m.snap.eq_bands[0].gain_db < saved_param_gain + 0.1);

    // 'R' flattens Parametric gain to 0.0 without leaving Parametric
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Rq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_mode == 0 && m.snap.eq_band_count == 1 && m.snap.eq_bands[0].gain_db == 0.0);

    // Inline numeric edit: double-click Freq -> "1250\r", Enter + Tab -> Q "2.5" + Tab -> Gain "-3.5\r",
    // Esc cancels without mutating, 2.5k -> 2500 Hz, dbl-click Pre -> "-4.2\r", dbl-click Graphic fader -> "4.5\r".
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[<0;22;21M\x1b[<0;22;21M1250\r\r\t2.5\t-3.5\r\x1b[<0;22;21M\x1b[<0;22;21M999\x1b[27u\x1b[<0;22;21M\x1b[<0;22;21M2.5k\r\x1b[<0;21;4M\x1b[<0;21;4M-4.2\rq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_mode == 0);
    assert(m.snap.eq_bands[0].freq_hz > 2499.0 && m.snap.eq_bands[0].freq_hz < 2501.0);
    assert(m.snap.eq_bands[0].q > 2.49 && m.snap.eq_bands[0].q < 2.51);
    assert(m.snap.eq_bands[0].gain_db > -3.51 && m.snap.eq_bands[0].gain_db < -3.49);
    assert(!m.snap.eq_auto_preamp && m.snap.eq_preamp_db > -4.21 && m.snap.eq_preamp_db < -4.19);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetPreamp));

    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "m\x1b[<0;6;20M\x1b[<0;6;20M4.5\rq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_mode == 1);
    assert(m.snap.eq_bands[0].gain_db > 4.49 && m.snap.eq_bands[0].gain_db < 4.51);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetGraphicBand));

    // Comma decimal (-2,75 -> -2.75), invalid lone '-' rejected, and active editor renders footer hint.
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[<0;6;20M\x1b[<0;6;20M-2,75\r\x1b[<0;6;20M\x1b[<0;6;20M-\rq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_bands[0].gain_db > -2.76 && m.snap.eq_bands[0].gain_db < -2.74);

    m.num_edit = kometa_tui::NumEditTarget.GraphicGain;
    m.num_band = 0;
    m.num_pristine = true;
    var fnum = loon::Frame { .. };
    assert(loon::begin(fnum, 120, 34));
    kometa_tui::tui_paint(m, fnum);
    var nout: u8[>..] = [];
    loon::snapshot(fnum, nout);
    assert(find(nout[..], "Enter Apply | Tab Next | Esc Cancel") >= 0);
    m.num_edit = kometa_tui::NumEditTarget.None;
    m.num_pristine = false;

    // Cassette Zen mode ('z') and Help overlay ('?') render + Phosphor goniometer
    kometa_tui::model_push_gonio(m, m.vis);
    kometa_tui::model_push_gonio(m, m.vis);
    m.zen_cassette = true;
    var fz = loon::Frame { .. };
    assert(loon::begin(fz, 120, 34));
    kometa_tui::tui_paint(m, fz);
    var zout: u8[>..] = [];
    loon::snapshot(fz, zout);
    assert(find(zout[..], "KOMETA MK-II") >= 0);
    assert(find(zout[..], "CrO2 TYPE II") >= 0);
    assert(find(zout[..], "[Space Play/Pause]") >= 0);
    assert(find(zout[..], "Rave Glow Spectrum") >= 0);
    m.zen_cassette = false;
    m.show_help = true;
    assert(loon::begin(fz, 120, 34));
    kometa_tui::tui_paint(m, fz);
    loon::snapshot(fz, zout);
    assert(find(zout[..], "KOMETA MK-II Keymap") >= 0);
    m.show_help = false;

    // QueueReorder ('J'), Crossfade ('}'), QueueClear ('X'), Mouse Tab-2 click (15,3) & WheelUp (10,10)
    m.rec_count = 0;
    m.snap.duration_ms = 60000;
    m.snap.crossfade_curve = 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "3J}X\x1b[<0;15;3M\x1b[<64;10;10M\x1b[<0;5;2Mq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.screen == kometa_tui::TuiScreen.Visualizer);
    assert(m.snap.crossfade_curve == 1);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.QueueMove));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetCrossfade));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.QueueClear));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SeekAbsMs));
}

fn test_step4_rec_clip_cue_and_swap() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    m.snap.dvr_secs = 14;
    kometa_ipc::ipc_set_text8(m.snap.queue_items[0].uri, m.snap.queue_items[0].uri_len, "track_a.flac");
    kometa_tui::tui_widgets_init();

    // Cassette Zen renders DVR, [o REC], [O Clip] and transitions to [* REC] when active
    m.zen_cassette = true;
    var f = loon::Frame { .. };
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    var out: u8[>..] = [];
    loon::snapshot(f, out);
    assert(find(out[..], "[o REC]") >= 0);
    assert(find(out[..], "[O Clip]") >= 0);
    assert(find(out[..], "DVR:14s") >= 0);

    // Key flow: Queue tab ('3') -> Cue ('B') -> Rec ('o') -> Clip ('O') -> Swap ('W') -> Exit Zen -> Quit
    m.zen_cassette = false;
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Buttons, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "3BoOWq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.recording);
    assert(m.snap.clip_count == 1);
    assert(m.snap.cued_active);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.DeckCueUri));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.RecordToggle));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SaveClip));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.DeckSwap));

    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "[*REC]") >= 0);
    assert(find(out[..], "Track A") >= 0);

    m.zen_cassette = true;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "[* REC]") >= 0);

    // Help overlay documents o/O/B/W
    m.zen_cassette = false;
    m.show_help = true;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "o Live WAV Rec") >= 0);

    // Drag-and-drop via bracketed paste opens 1st dropped quoted file and queues remaining files
    m.show_help = false;
    m.zen_cassette = true;
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[200~\"D:\\My Music\\track 1.mp3\" \"D:\\My Music\\track 2.flac\"\x1b[201~q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.QueueOpenUri));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.QueueAddUri));
    assert(kometa_ipc::ipc_text(m.rec_cmds[0].text, m.rec_cmds[0].text_len) == "D:\\My Music\\track 1.mp3");
    assert(kometa_ipc::ipc_text(m.rec_cmds[1].text, m.rec_cmds[1].text_len) == "D:\\My Music\\track 2.flac");

    // Two-pass EQ Braille curve avoids merging -12dB grid dots (`⠶`) into flat tail cells
    var g10 = kometa_dsp::EqualizerRack { .. };
    g10.init(48000);
    g10.set_mode(kometa_dsp::EqMode.Graphic10);
    var b0 = g10.bands[0];
    b0.gain_db = 11.0;
    assert(g10.set_band(0, b0));
    var b2 = g10.bands[2];
    b2.gain_db = -7.0;
    assert(g10.set_band(2, b2));
    var b5 = g10.bands[5];
    b5.gain_db = 7.0;
    assert(g10.set_band(5, b5));
    g10.set_preamp(g10.recommended_preamp_db());
    var meq = kometa_tui::TuiModel { .. };
    seed_demo_model(meq);
    meq.local_eq = g10;
    meq.snap.eq_mode = 1;
    meq.snap.eq_band_count = 10;
    meq.snap.eq_auto_preamp = true;
    meq.snap.eq_preamp_db = g10.preamp_db;
    for i in 10 {
        meq.snap.eq_bands[i] = kometa_ipc::EqBandDto {
            enabled: true, channel: 0, kind: 5, freq_hz: g10.bands[i].freq_hz, q: g10.bands[i].q, gain_db: g10.bands[i].gain_db,
        };
    }
    kometa_tui::model_recompute_curve(meq);
    assert(loon::begin(f, 110, 32));
    kometa_tui::tui_paint(meq, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Graphic-10") >= 0);
    assert(find(out[..], "Peak:0.0dB") >= 0);
    assert(find(out[..], "⠶") < 0);

    // Language-independent Kitty CSI-u base_layout_key shortcuts (e.g. non-Latin keys carrying Latin base_scalar)
    var mloc = kometa_tui::TuiModel { .. };
    seed_demo_model(mloc);
    assert(!mloc.vu_analog && !mloc.zen_cassette);
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        // Send U+03B6 ('ζ', base 'z'), U+03A6 (Shift+'Φ', base 'v' + shift=2), U+03C9 ('ω', base 'q')
        assert(loon_test::send(sess, "\x1b[950::122;1u\x1b[934::118;2u\x1b[969::113;1u"));
        assert(kometa_tui::tui_run(sess, mloc, 15));
        true
    });
    assert(mloc.zen_cassette);
    assert(mloc.vu_analog);
    assert(!has_cmd(mloc, kometa_ipc::DaemonCmdKind.Quit));

    // Footer shows q Bg | ^Q Stop and m Mode without duplicating 'z Tape'; clean header badges, pills & LIM:ACT
    mloc.zen_cassette = false;
    mloc.show_help = false;
    mloc.vis.lim_active = true;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(mloc, f);
    loon::snapshot(f, out);
    assert(find(out[..], "[z] Tape") >= 0);
    assert(find(out[..], "z Tape") < 0);
    assert(find(out[..], "q Bg | ^Q Stop") >= 0);
    assert(find(out[..], "m Mode") >= 0);
    assert(find(out[..], "[m:Param]") >= 0);
    assert(find(out[..], "[Byp:--]") >= 0);
    assert(find(out[..], "[Auto:--]") >= 0);
    assert(find(out[..], "[PLAY]") < 0 && find(out[..], "PLAY") >= 0);
    assert(find(out[..], "Vol: 80%") >= 0);
    assert(find(out[..], "WSOLA") < 0);
    assert(find(out[..], "[EQ:ON]") < 0 && find(out[..], "EQ:ON") >= 0);
    assert(find(out[..], "LIM:ACT") >= 0);
    mloc.vis.lim_active = false;

    // WSOLA appears when rate != 1.00 with pitch_preserve=true; VAR appears when pitch_preserve=false.
    mloc.snap.playback_rate = 1.25;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(mloc, f);
    loon::snapshot(f, out);
    assert(find(out[..], "[WSOLA]") < 0 && find(out[..], "1.25x WSOLA") >= 0);
    mloc.snap.playback_rate = 1.0;
    mloc.snap.pitch_preserve = false;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(mloc, f);
    loon::snapshot(f, out);
    assert(find(out[..], "1.00x VAR") >= 0);
    mloc.snap.pitch_preserve = true;

    // During clip hold after transient decays, !CLIP! & Hold stay red while calm L -8.4 stays unhighlighted.
    mloc.vu_analog = false;
    mloc.clip_hold_l = 18;
    mloc.vis.clip_l = false;
    mloc.vis.clip_r = false;
    mloc.vis.l_peak_db = -8.4;
    mloc.vis.l_hold_db = 0.0;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(mloc, f);
    loon::snapshot(f, out);
    assert(find(out[..], "!CLIP!") >= 0);
    let c_badge, ok_cb = loon::cell_at(f, 110, 4);
    let c_cur_l, ok_cl = loon::cell_at(f, 110, 5);
    let c_hold_l, ok_hl = loon::cell_at(f, 110, 9);
    let clip_bg = loon::rgb(0xE11D48);
    assert(ok_cb && ok_cl && ok_hl);
    assert(c_badge.style.bg == clip_bg && c_hold_l.style.bg == clip_bg);
    assert(c_cur_l.style.bg != clip_bg);
    mloc.clip_hold_l = 0;

    // First-open Quick Guide renders q vs Ctrl+Q explanation, marks .tui_welcomed once, and Ctrl+Q emits DaemonCmdKind.Quit
    let wdir = str(".lit/cache/tui_welcome_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    let _ = make_dir(wdir[..]);
    assert(kometa_tui::tui_mark_first_open(wdir[..]));
    assert(!kometa_tui::tui_mark_first_open(wdir[..]));

    mloc.show_welcome = true;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(mloc, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Quick Guide") >= 0);
    assert(find(out[..], "Ctrl+Q") >= 0);

    // Dismiss welcome with Enter, enter URL typing mode, and verify Ctrl+Q (\x11) stops daemon cleanly
    mloc.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\r3\t\t\x11"));
        assert(kometa_tui::tui_run(sess, mloc, 15));
        true
    });
    assert(!mloc.show_welcome);
    assert(has_cmd(mloc, kometa_ipc::DaemonCmdKind.Quit));

    // Russian/non-Latin Ctrl+Q via Kitty CSI-u base_layout_key ('й' base 'q' + ctrl=5) also stops daemon
    mloc.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[1081::113;5u"));
        assert(kometa_tui::tui_run(sess, mloc, 15));
        true
    });
    assert(has_cmd(mloc, kometa_ipc::DaemonCmdKind.Quit));

    // UTF-8 Cyrillic + U+2014 em-dash drop normalization and file:/// percent-decoding
    var cleaned: u8[>..] = [];
    kometa_tui::tui_clean_dropped_uri("  \"C:\\Music\\CREAM SODA — ГЛАМУР.flac\" \r\n", cleaned);
    assert(cleaned[..] == "C:\\Music\\CREAM SODA — ГЛАМУР.flac");
    kometa_tui::tui_clean_dropped_uri("file:///C:/Music/HLEB%20-%20%D0%A7%D0%B0%D0%B9%2C%20%D1%81%D0%B0%D1%85%D0%B0%D1%80.mp3", cleaned);
    assert(cleaned[..] == "C:/Music/HLEB - Чай, сахар.mp3");
}

fn test_fixed_width_formatters_and_dedup() {
    var out: u8[>..] = [];

    // tui_fmt_signed1: always 6 bytes in [-99.9, +99.9] (clamped)
    kometa_tui::tui_fmt_signed1(-99.9, out);
    assert(out.len == 6 && out[..] == " -99.9");
    kometa_tui::tui_fmt_signed1(-120.0, out);
    assert(out.len == 6 && out[..] == " -99.9");
    kometa_tui::tui_fmt_signed1(-14.0, out);
    assert(out.len == 6 && out[..] == " -14.0");
    kometa_tui::tui_fmt_signed1(-5.9, out);
    assert(out.len == 6 && out[..] == "  -5.9");
    kometa_tui::tui_fmt_signed1(-0.04, out);
    assert(out.len == 6 && out[..] == "  +0.0");
    kometa_tui::tui_fmt_signed1(0.0, out);
    assert(out.len == 6 && out[..] == "  +0.0");
    kometa_tui::tui_fmt_signed1(5.9, out);
    assert(out.len == 6 && out[..] == "  +5.9");
    kometa_tui::tui_fmt_signed1(9.96, out);
    assert(out.len == 6 && out[..] == " +10.0");
    kometa_tui::tui_fmt_signed1(150.0, out);
    assert(out.len == 6 && out[..] == " +99.9");
    var zero: f64 = 0.0;
    let nan_v = zero / zero;
    kometa_tui::tui_fmt_signed1(nan_v, out);
    assert(out.len == 6 && out[..] == "  +0.0");

    // tui_fmt_meter_db: always 6 bytes, "  --.-" at/below floor or NaN
    kometa_tui::tui_fmt_meter_db(nan_v, -99.5, out);
    assert(out.len == 6 && out[..] == "  --.-");
    kometa_tui::tui_fmt_meter_db(-120.0, -99.5, out);
    assert(out.len == 6 && out[..] == "  --.-");
    kometa_tui::tui_fmt_meter_db(-69.5, -69.5, out);
    assert(out.len == 6 && out[..] == "  --.-");
    kometa_tui::tui_fmt_meter_db(-15.2, -69.5, out);
    assert(out.len == 6 && out[..] == " -15.2");

    // tui_fmt_signed2: always 6 bytes in [-99.99, +99.99] (clamped)
    kometa_tui::tui_fmt_signed2(-1.00, out);
    assert(out.len == 6 && out[..] == " -1.00");
    kometa_tui::tui_fmt_signed2(-0.05, out);
    assert(out.len == 6 && out[..] == " -0.05");
    kometa_tui::tui_fmt_signed2(0.00, out);
    assert(out.len == 6 && out[..] == " +0.00");
    kometa_tui::tui_fmt_signed2(0.05, out);
    assert(out.len == 6 && out[..] == " +0.05");
    kometa_tui::tui_fmt_signed2(0.90, out);
    assert(out.len == 6 && out[..] == " +0.90");
    kometa_tui::tui_fmt_signed2(1.00, out);
    assert(out.len == 6 && out[..] == " +1.00");
    kometa_tui::tui_fmt_signed2(-10.00, out);
    assert(out.len == 6 && out[..] == "-10.00");
    kometa_tui::tui_fmt_signed2(9.999, out);
    assert(out.len == 6 && out[..] == "+10.00");
    kometa_tui::tui_fmt_signed2(-99.99, out);
    assert(out.len == 6 && out[..] == "-99.99");
    kometa_tui::tui_fmt_signed2(150.0, out);
    assert(out.len == 6 && out[..] == "+99.99");
    kometa_tui::tui_fmt_signed2(nan_v, out);
    assert(out.len == 6 && out[..] == " +0.00");

    // tui_fmt_pct3: always 4 bytes, clamped 0..999
    kometa_tui::tui_fmt_pct3(-5, out);
    assert(out.len == 4 && out[..] == "  0%");
    kometa_tui::tui_fmt_pct3(0, out);
    assert(out.len == 4 && out[..] == "  0%");
    kometa_tui::tui_fmt_pct3(9, out);
    assert(out.len == 4 && out[..] == "  9%");
    kometa_tui::tui_fmt_pct3(89, out);
    assert(out.len == 4 && out[..] == " 89%");
    kometa_tui::tui_fmt_pct3(100, out);
    assert(out.len == 4 && out[..] == "100%");

    // Visualizer at 120x34: footer shows `e EQ-ovr` (not `e +EQ`), header/progress use fixed-width %,
    // and bottom telemetry strip hides duplicate `Tap:` and `Rate:` while Meters rail is visible.
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.screen = kometa_tui::TuiScreen.Visualizer;
    m.snap.volume = 0.09;
    m.snap.duration_ms = 60000;
    m.snap.position_ms = 5400;
    m.vis.position_ms = 5400;
    m.vis.balance = -0.05;
    m.show_spec_eq = false;

    var f = loon::Frame { .. };
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "e EQ-ovr") >= 0);
    assert(find(out[..], "e +EQ") < 0);
    assert(find(out[..], "Vol:  9%") >= 0);
    assert(find(out[..], "  9% ") >= 0);
    assert(find(out[..], "Tap:Post-EQ [v]") >= 0);

    var tel_out: u8[>..] = [];
    loon::snapshot(f, loon::Rect { 0, 32, 98, 1 }, tel_out);
    assert(find(tel_out[..], "Bal: -0.05") >= 0);
    assert(find(tel_out[..], "[e]EQ-ovr") >= 0);
    assert(find(tel_out[..], "Tap:") < 0);
    assert(find(tel_out[..], "Rate:") < 0);

    var foot_out: u8[>..] = [];
    loon::snapshot(f, loon::Rect { 0, 33, 120, 1 }, foot_out);
    assert(find(foot_out[..], "[z] Tape") < 0 && find(foot_out[..], "[?] Help") < 0);

    m.show_spec_eq = true;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, loon::Rect { 0, 32, 98, 1 }, tel_out);
    assert(find(tel_out[..], "EQ-ovr:ON") >= 0);
    assert(find(tel_out[..], "+EQ:ON") < 0);

    // Goniometer crossfade % uses fixed 4-byte tui_fmt_pct3
    m.vis.crossfading = true;
    m.vis.crossfade_a = 0.09;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Goniometer [XF:  9%]") >= 0);
    m.vis.crossfading = false;

    // Narrow Visualizer (< 90 cols, Meters rail hidden): telemetry shows Post-EQ and signed Corr.
    var f_narrow = loon::Frame { .. };
    assert(loon::begin(f_narrow, 80, 30));
    kometa_tui::tui_paint(m, f_narrow);
    loon::snapshot(f_narrow, loon::Rect { 0, 28, 80, 1 }, tel_out);
    assert(find(tel_out[..], "Post-EQ") >= 0);
    assert(find(tel_out[..], "Corr: +0.92") >= 0);

    // Cassette Zen tape readout keeps fixed-width % and 6-byte LUFS-S.
    m.zen_cassette = true;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "(  9%)  LUFS-S: -15.2") >= 0);
}

fn main() {
    test_fixed_width_formatters_and_dedup();
    test_responsive_renders();
    test_headless_interaction_session();
    test_presets_apo_paste_mouse_and_queue_cmds();
    test_step4_rec_clip_cue_and_swap();
    print("tui views tests ok\n");
}
