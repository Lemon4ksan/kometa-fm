// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui views tests ok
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
    assert(find(out[..], "Playlists") >= 0);
    assert(find(out[..], "Now Playing") >= 0);
    assert(find(out[..], "[D] DSP Tools") >= 0);
    assert(find(out[..], "File Browser") >= 0);
    assert(find(out[..], "DSP & SignalGenerator") < 0);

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
        // Global '=' raises Volume even on Tab 1; 'k' raises Parametric Band 0 gain (+1 dB)
        assert(loon_test::send(sess, "=kq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.volume > 0.84);
    assert(m.mag_db[15] > init_mag0);

    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        // Switch mode -> Graphic10, tab to Vis ('2') + toggle tap ('v'), tab to Queue ('3') + URL input
        assert(loon_test::send(sess, "m2v3\t\t\t\thttp://live.fm/a.aac\r\x1b[27u q"));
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
    assert(m.snap.eq_mode == 0);
    assert(m.vu_analog);
    assert(m.snap.eq_band_count == 4 && m.snap.eq_bands[0].gain_db > 1.3 && m.snap.eq_bands[1].gain_db > 2.3);
    assert(init_g0 != 999.0);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetBand));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqLoadPreset));
    m.vu_analog = false;
    let warm_cnt = m.snap.eq_band_count;
    let warm_f0 = m.snap.eq_bands[0].freq_hz;
    let warm_g0 = m.snap.eq_bands[0].gain_db;
    let _ = saved_param_freq;
    let _ = saved_param_gain;

    // Clicking mode pill (63,18) x3 -> G10/G15/G31, header EQ badge (6,4) -> Parametric restores saved bands
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[<0;63;18M\x1b[<0;63;18M\x1b[<0;63;18M\x1b[<0;6;4Mq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_mode == 0);
    assert(m.snap.eq_band_count == warm_cnt);
    assert(m.snap.eq_bands[0].freq_hz > warm_f0 - 0.1 && m.snap.eq_bands[0].freq_hz < warm_f0 + 0.1);
    assert(m.snap.eq_bands[0].gain_db > warm_g0 - 0.1 && m.snap.eq_bands[0].gain_db < warm_g0 + 0.1);

    // 'R' flattens Parametric gain to 0.0 without leaving Parametric
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Rq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_mode == 0 && m.snap.eq_band_count == warm_cnt && m.snap.eq_bands[0].gain_db == 0.0);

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

    // QueueReorder ('J'), Crossfade ('}'), QueueClear ('X'), Mouse Tab-2 click (15,3) & WheelUp (10,10) + Row-0 Seek (50,1)
    m.rec_count = 0;
    m.snap.duration_ms = 60000;
    m.snap.crossfade_curve = 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "3J}X\x1b[<0;15;3M\x1b[<64;10;10M\x1b[<0;50;1Mq"));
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
    assert(find(out[..], "[ EQ APO ]") >= 0 && find(out[..], "1 EQ APO") < 0);
    assert(find(out[..], "i/+ Add | f Type") >= 0);
    assert(find(out[..], "[m:Param]") >= 0);
    assert(find(out[..], "[Byp:Off]") >= 0);
    assert(find(out[..], "[Auto:Off]") >= 0);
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
    let wflag = str(wdir[..], "/.tui_welcomed");
    defer {
        let _ = delete_file(wflag[..]);
        let _ = delete_dir(wdir[..]);
    }
    let _ = delete_file(wflag[..]);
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
        assert(loon_test::send(sess, "\r3\t\t\t\t\x11"));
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

fn test_chrome_footer_eq_split_and_fader_drag() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.snap.duration_ms = 60000;
    m.snap.position_ms = 30000;
    m.vis.position_ms = 30000;
    m.snap.volume = 0.80;
    m.snap.playback_rate = 1.0;

    var f = loon::Frame { .. };
    var row0: u8[>..] = [];
    var row2: u8[>..] = [];
    var foot: u8[>..] = [];
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, loon::Rect { 0, 0, 120, 1 }, row0);
    loon::snapshot(f, loon::Rect { 0, 2, 120, 1 }, row2);
    loon::snapshot(f, loon::Rect { 0, 33, 120, 1 }, foot);

    // Seek bar shares row 0 with track title; tabs on row 2 drop `1 2 3`; Vol/Rate/EQ sit in footer right
    assert(find(row0[..], "50%") >= 0 && find(row0[..], "Vol:") < 0);
    assert(find(row2[..], "[ EQ APO ]") >= 0 && find(row2[..], "[ Visualizer ]") >= 0 && find(row2[..], "[ Queue & Sources ]") >= 0);
    assert(find(row2[..], "1 EQ APO") < 0);
    assert(find(foot[..], "Vol: 80%") >= 0 && find(foot[..], "1.00x") >= 0 && find(foot[..], "EQ:ON") >= 0);
    assert(m.seek_rect.y == 0 && m.seek_rect.width >= 10);
    assert(m.eq_div_rect.height == 1);

    // Clicking y=1 hairline divider above tabs must NOT emit SeekAbsMs
    m.rec_count = 0;
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    let div_x = m.seek_rect.x + 4 + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", div_x, ";2Mq")));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.SeekAbsMs));

    // Clicking & dragging EQ horizontal divider changes eq_split_pct; 1-row drag down moves strictly +1 row; double-click resets to 48
    let eq_y0 = m.eq_div_rect.y + 1;
    let eq_y1 = eq_y0 - 4;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;20;", eq_y0, "M\x1b[<32;20;", eq_y1, "M\x1b[<0;20;", eq_y1, "mq")));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.eq_split_pct < 48);
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    let eq_dy = m.eq_div_rect.y + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;20;", eq_dy, "M\x1b[<0;20;", eq_dy, "Mq")));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.eq_split_pct == 48 && m.eq_top_rows == 0);
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    let dn_y0 = m.eq_div_rect.y + 1;
    let dn_h0 = (m.eq_div_rect.y - m.eq_view_rect.y) + 1;
    let dn_y1 = dn_y0 + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;20;", dn_y0, "M\x1b[<32;20;", dn_y1, "M\x1b[<0;20;", dn_y1, "mq")));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.eq_top_rows == dn_h0 + 1);

    // Queue double-click triggers QueueJumpIndex immediately
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "3q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    let q_x = m.q_list_rect.x + 2 + 1;
    let q_y = m.q_list_rect.y + 1 + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", q_x, ";", q_y, "M\x1b[<0;", q_x, ";", q_y, "Mq")));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.QueueJumpIndex));
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "1q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);

    // Footer EQ:ON click toggles bypass
    let eq_fx = m.eq_footer_rect.x + 2 + 1;
    let eq_fy = m.eq_footer_rect.y + 1;
    assert(!m.snap.eq_bypass);
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", eq_fx, ";", eq_fy, "Mq")));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_bypass);

    // Graphic-10 fader vertical click & drag moves gain to positive/negative dB
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "m q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    let fd_x = m.eq_body_rect.x + 6 + 2;
    let fd_top = m.eq_fader_y0 + 1;
    let fd_bot = m.eq_fader_y0 + m.eq_fader_h;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", fd_x, ";", fd_top, "M\x1b[<32;", fd_x, ";", fd_bot, "M\x1b[<0;", fd_x, ";", fd_bot, "mq")));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_bands[0].gain_db < -3.0);
}

fn find_cmd_kind(m: const kometa_tui::TuiModel&, k: kometa_ipc::DaemonCmdKind) -> kometa_ipc::DaemonCmd, bool {
    let n = min(m.rec_count, 16);
    for i in n {
        if m.rec_cmds[i].kind == k { return m.rec_cmds[i], true; }
    }
    return kometa_ipc::DaemonCmd { .. }, false;
}

fn test_screen3_full_queue_reorder_and_wheel() {
    defer { kometa_tui::tui_queue_reset(); kometa_tui::tui_browser_reset(); }
    kometa_tui::tui_queue_reset();
    kometa_tui::tui_browser_reset();

    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.show_welcome = false;
    m.screen = kometa_tui::TuiScreen.QueueSources;
    m.q_focus = kometa_tui::QueueSubFocus.QueueList;

    var q_refs: kometa_ipc::QueueItemRef[24] = [kometa_ipc::QueueItemRef { .. }; 24];
    var q_lbls: u8[32][24]                   = [[0; 32]; 24];
    var q_uris: u8[48][24]                   = [[0; 48]; 24];
    for i in 24 {
        let lbl = str(if i + 1 < 10 { "0" } else { "" }, i + 1, " Track");
        let uri = str("file:///music/t", i + 1, ".mp3");
        q_lbls[i][..lbl.len].copy_from(lbl[..]);
        q_uris[i][..uri.len].copy_from(uri[..]);
        q_refs[i] = kometa_ipc::QueueItemRef {
            uri:         q_uris[i][..uri.len],
            label:       q_lbls[i][..lbl.len],
            duration_ms: 95000 + ((i as u64) * 1000),
            is_stream:   false,
        };
    }
    var q_pkt = kometa_ipc::DaemonQueueText { .. };
    assert(kometa_ipc::ipc_encode_queue_text(42, 0, 24, q_refs[..], q_pkt));
    assert(kometa_tui::tui_queue_sync_text(q_pkt));
    m.snap.queue_count = 24;

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Queue (24)") >= 0);
    assert(find(out[..], "01 Track") >= 0);
    assert(find(out[..], "24 Track") < 0);

    // Wheel scroll over Queue list scrolls q_scroll without changing volume, then Shift+Down/Up reorders.
    let wx = m.q_list_rect.x + 3;
    let wy = m.q_list_rect.y + 3;
    let rx = m.q_rep_rect.x + 1;
    let ry = m.q_rep_rect.y + 1;
    let sx = m.q_shuf_rect.x + 1;
    let sy = m.q_shuf_rect.y + 1;
    let wheel_dn = str("\x1b[<65;", wx, ";", wy, "M");
    let click_rep = str("\x1b[<0;", rx, ";", ry, "M\x1b[<0;", rx, ";", ry, "m");
    let click_shuf = str("\x1b[<0;", sx, ";", sy, "M\x1b[<0;", sx, ";", sy, "m");

    m.rec_count = 0;
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[1;2B"));
        for _ in 6 { assert(loon_test::send(sess, wheel_dn[..])); }
        assert(loon_test::send(sess, click_rep[..]));
        assert(loon_test::send(sess, click_shuf[..]));
        assert(loon_test::send(sess, "q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.q_scroll > 0);
    assert(m.snap.volume > 0.79 && m.snap.volume < 0.81);
    let mv_cmd, has_mv = find_cmd_kind(m, kometa_ipc::DaemonCmdKind.QueueMove);
    assert(has_mv && mv_cmd.arg_i64 == 0 && mv_cmd.arg_i64_b == 1);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetRepeat));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetShuffle));

    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "24 Track") >= 0);
}

fn test_screen3_file_browser_drives_filter_and_path() {
    let base_dir = str(".lit/cache/tui_s3_br_", kometa_ipc::proc_pid());
    let alb_dir = str(base_dir[..], "/Albums");
    let hid_dir = str(base_dir[..], "/.hidden_dir");
    let flac_p = str(base_dir[..], "/01_song.flac");
    let mp3_p = str(base_dir[..], "/02_mix.mp3");
    let hid_p = str(base_dir[..], "/.hidden.mp3");
    let txt_p = str(base_dir[..], "/notes.txt");
    defer {
        let _ = delete_file(flac_p[..]);
        let _ = delete_file(mp3_p[..]);
        let _ = delete_file(hid_p[..]);
        let _ = delete_file(txt_p[..]);
        let _ = delete_dir(alb_dir[..]);
        let _ = delete_dir(hid_dir[..]);
        let _ = delete_dir(base_dir[..]);
        kometa_tui::tui_browser_reset();
    }
    if !is_dir(".lit") { let _ = make_dir(".lit"); }
    if !is_dir(".lit/cache") { let _ = make_dir(".lit/cache"); }
    let _ = make_dir(base_dir[..]);
    let _ = make_dir(alb_dir[..]);
    let _ = make_dir(hid_dir[..]);
    assert(write_file(flac_p[..], "fLaC"));
    assert(write_file(mp3_p[..], "ID3"));
    assert(write_file(hid_p[..], "ID3"));
    assert(write_file(txt_p[..], "notes"));

    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.show_welcome = false;
    m.screen = kometa_tui::TuiScreen.QueueSources;
    m.q_focus = kometa_tui::QueueSubFocus.FileBrowser;
    assert(kometa_tui::tui_browser_open_dir(m, base_dir[..], true));

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    let p_alb = find(out[..], "[DIR] Albums");
    let p_flac = find(out[..], "01_song.flac");
    assert(p_alb >= 0 && p_flac > p_alb);
    assert(find(out[..], "02_mix.mp3") >= 0);
    assert(find(out[..], "notes.txt") < 0);
    assert(find(out[..], ".hidden.mp3") < 0);
    assert(find(out[..], ".hidden_dir") < 0);

    // Toggle [All] via button click -> non-media & hidden files appear; then inspect Path edit + Drives.
    let fx = m.q_all_btn_rect.x + 1;
    let fy = m.q_all_btn_rect.y + 1;
    let px = m.q_path_rect.x + 8;
    let py = m.q_path_rect.y + 1;
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", fx, ";", fy, "M\x1b[<0;", fx, ";", fy, "m")[..]));
        assert(loon_test::send(sess, str("\x1b[<0;", px, ";", py, "M\x1b[<0;", px, ";", py, "m")[..]));
        assert(loon_test::send(sess, "\x1b[27u q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.browser_filter_all);
    assert(!m.browser_path_edit);
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "notes.txt") >= 0);
    assert(find(out[..], ".hidden.mp3") >= 0);

    // Drives view & Windows root Backspace -> Drives (prevents broken `C:/..`).
    if is_dir("C:/") {
        assert(kometa_tui::tui_browser_open_dir(m, "C:/", true));
        m.q_focus = kometa_tui::QueueSubFocus.FileBrowser;
        assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
            assert(loon_test::send(sess, "\x7fq"));
            assert(kometa_tui::tui_run(sess, m, 15));
            true
        });
        assert(kometa_tui::g_browser.in_drives);
        assert(loon::begin(f, 120, 34));
        kometa_tui::tui_paint(m, f);
        loon::snapshot(f, out);
        assert(find(out[..], "[DRV]") >= 0);
    }
}

fn test_screen3_playlists_ui_and_crud() {
    defer { kometa_tui::tui_queue_reset(); kometa_tui::tui_browser_reset(); }
    kometa_tui::tui_queue_reset();
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.show_welcome = false;
    m.screen = kometa_tui::TuiScreen.QueueSources;
    m.q_focus = kometa_tui::QueueSubFocus.Playlists;

    var pl = kometa_ipc::DaemonPlaylistList { count: 2, rev: 1, .. };
    kometa_ipc::ipc_set_text8(pl.names[0], pl.lens[0], "Morning");
    kometa_ipc::ipc_set_text8(pl.names[1], pl.lens[1], "Night");
    kometa_ipc::ipc_set_text8(pl.active, pl.active_len, "Morning");
    kometa_tui::model_sync_playlists(m, pl);

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Playlists [Morning]") >= 0);
    assert(find(out[..], "Night") >= 0);
    assert(find(out[..], "[+New]") >= 0 && find(out[..], "[Save]") >= 0 && find(out[..], "[Del]") >= 0);

    m.rec_count = 0;
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[B\rcChill\rsxq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.pl_creating && !m.pl_modal_open);
    assert(m.snap.queue_count == 2);
    assert(m.pl_sel == 1 && m.playlists.count == 2);
    let ld_c, ok_l = find_cmd_kind(m, kometa_ipc::DaemonCmdKind.PlaylistLoad);
    assert(ok_l && kometa_ipc::ipc_text(ld_c.text, ld_c.text_len) == "Night");
    let new_c, ok_n = find_cmd_kind(m, kometa_ipc::DaemonCmdKind.PlaylistNewPreserve);
    assert(ok_n && kometa_ipc::ipc_text(new_c.text, new_c.text_len) == "Chill");
    let sv_c, ok_s = find_cmd_kind(m, kometa_ipc::DaemonCmdKind.PlaylistSave);
    assert(ok_s && kometa_ipc::ipc_text(sv_c.text, sv_c.text_len) == "Chill");
    let del_c, ok_d = find_cmd_kind(m, kometa_ipc::DaemonCmdKind.PlaylistDelete);
    assert(ok_d && kometa_ipc::ipc_text(del_c.text, del_c.text_len) == "Chill");

    // '+' in Playlists also opens safe PlaylistNewPreserve modal without wiping queue
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "+PlusMix\rxq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.queue_count == 2 && m.playlists.count == 2);
    let plus_c, ok_plus = find_cmd_kind(m, kometa_ipc::DaemonCmdKind.PlaylistNewPreserve);
    assert(ok_plus && kometa_ipc::ipc_text(plus_c.text, plus_c.text_len) == "PlusMix");
}

fn test_screen3_dsp_modal_and_splitters() {
    let base_dir = str(".lit/cache/tui_s3_cfg_", kometa_ipc::proc_pid());
    let cfg_path = str(base_dir[..], "/tui_vis.json");
    defer {
        let _ = delete_file(cfg_path[..]);
        let _ = delete_dir(base_dir[..]);
    }
    if !is_dir(".lit") { let _ = make_dir(".lit"); }
    if !is_dir(".lit/cache") { let _ = make_dir(".lit/cache"); }
    let _ = make_dir(base_dir[..]);

    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    kometa_ipc::ipc_set_text16(m.vis_cfg_path, m.vis_cfg_len, cfg_path[..]);
    m.show_welcome = false;
    m.screen = kometa_tui::TuiScreen.QueueSources;

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    let dx = m.q_div_rect.x + 1;
    let dy = m.q_div_rect.y + 4;
    let rx = m.q_rdiv_rect.x + max(1, m.q_rdiv_rect.width - 6);
    let ry = m.q_rdiv_rect.y + 1;

    // Open DSP modal via 'D', inspect layout, click [w]Pitch + [Esc/X Close].
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Dq"));
        assert(kometa_tui::tui_run(sess, m, 10));
        true
    });
    assert(m.show_dsp_modal);
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "DSP & Audio Tools") >= 0);
    assert(find(out[..], "[Esc/X Close]") >= 0);
    assert(find(out[..], "[w]Pitch:") >= 0 && find(out[..], "[W]Swap:") >= 0);

    let px = m.q_dsp_ctrl_rects[0].x + 1;
    let py = m.q_dsp_ctrl_rects[0].y + 1;
    let cx = m.q_dsp_close_rect.x + 2;
    let cy = m.q_dsp_close_rect.y + 1;
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", px, ";", py, "M\x1b[<0;", px, ";", py, "m")[..]));
        assert(loon_test::send(sess, str("\x1b[<0;", cx, ";", cy, "M\x1b[<0;", cx, ";", cy, "m")[..]));
        assert(loon_test::send(sess, "q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetPitchPreserve));
    assert(!m.show_dsp_modal);

    // Clicking meter rail divider while DSP modal is open dismisses modal instead of dragging rail; clicking Tab 1 clears modal
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "D\x1b[<0;95;6M\x1b[<0;95;6mq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_dsp_modal && m.vis_layout.drag_div_idx < 0);
    let tab0_x = m.tab_rects[0].x + 2;
    let tab0_y = m.tab_rects[0].y + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("D\x1b[<0;", tab0_x, ";", tab0_y, "M\x1b[<0;", tab0_x, ";", tab0_y, "m3q")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_dsp_modal);

    // Drag both dividers (including Release-only drag without Move) to change percentages, then double-click to reset (54 / 42) + persist JSON.
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", dx, ";", dy, "M\x1b[<0;", dx + 12, ";", dy, "m")[..]));
        assert(loon_test::send(sess, str("\x1b[<0;", rx, ";", ry, "M\x1b[<0;", rx, ";", ry + 5, "m")[..]));
        assert(loon_test::send(sess, "q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.q_split_pct > 54);
    assert(m.q_right_split_pct > 42);

    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    let dx2 = m.q_div_rect.x + 1;
    let rx2 = m.q_rdiv_rect.x + max(1, m.q_rdiv_rect.width - 6);
    let ry2 = m.q_rdiv_rect.y + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", dx2, ";", dy, "M\x1b[<0;", dx2, ";", dy, "m\x1b[<0;", dx2, ";", dy, "M\x1b[<0;", dx2, ";", dy, "m")[..]));
        assert(loon_test::send(sess, str("\x1b[<0;", rx2, ";", ry2, "M\x1b[<0;", rx2, ";", ry2, "m\x1b[<0;", rx2, ";", ry2, "M\x1b[<0;", rx2, ";", ry2, "m")[..]));
        assert(loon_test::send(sess, "q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.q_split_pct == 54 && m.q_right_split_pct == 42);
    var saved = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(saved);
    assert(kometa_tui::vis_layout_load_json(saved, cfg_path[..]));
    assert(saved.q_split_pct == 54 && saved.q_right_split_pct == 42);
}

fn test_screen3_marquee_utf8_and_now_playing_cover() {
    defer {
        kometa_tui::tui_queue_reset();
        kometa_tui::tui_browser_reset();
        kometa_tui::tui_cover_reset_cache();
    }
    kometa_tui::tui_queue_reset();
    kometa_tui::tui_browser_reset();
    kometa_tui::tui_cover_reset_cache();

    // 1) UTF-8 safe truncation preserves valid codepoints + "..." without mid-byte slicing
    let utf8_long = "Привет Коммета — Длинный Радио Поток Live";
    var trunc_buf: u8[..128] = [];
    kometa_tui::tui_utf8_truncate_dots(utf8_long[..], 16, trunc_buf);
    assert(kometa_tui::tui_utf8_display_width(trunc_buf[..]) <= 16);
    assert(find(trunc_buf[..], "...") >= 0);

    // 2) ui_tick advances monotonically even while paused, driving Row-0 + Screen-3 smooth marquee
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.show_welcome = false;
    m.snap.playing = false;
    m.screen = kometa_tui::TuiScreen.QueueSources;
    m.q_focus = kometa_tui::QueueSubFocus.QueueList;
    let long_title = "AlphaBravoCharlieDeltaEchoFoxtrotGolfHotelIndiaJulietKiloLimaMikeNovember";
    let long_inactive = "OmegaInactiveLongTitleOneTwoThreeFourFiveSixSevenEightNineTenElevenTwelve";
    kometa_ipc::ipc_set_text8(m.snap.title, m.snap.title_len, long_title);

    var q_refs: kometa_ipc::QueueItemRef[2] = [kometa_ipc::QueueItemRef { .. }; 2];
    q_refs[0] = kometa_ipc::QueueItemRef { uri: "http://stream.test/now", label: long_title, duration_ms: 0, is_stream: true };
    q_refs[1] = kometa_ipc::QueueItemRef { uri: "http://stream.test/two", label: long_inactive, duration_ms: 0, is_stream: true };
    var q_pkt = kometa_ipc::DaemonQueueText { .. };
    assert(kometa_ipc::ipc_encode_queue_text(7, 0, 2, q_refs[..], q_pkt));
    assert(kometa_tui::tui_queue_sync_text(q_pkt));
    kometa_ipc::ipc_set_text16(m.snap.uri, m.snap.uri_len, "http://stream.test/now");
    m.snap.queue_count = 2;

    var lp = loon_terminal::EventLoop { .. };
    for _ in 5 {
        let _ = kometa_tui::tui_update(m, lp, loon_terminal::Event.Tick { 1 }, "");
    }
    assert(m.ui_tick == 5);

    // Start hold (tick=0) shows prefix; tick=102 (after 66t hold + 36t = +6 cols) scrolls Row-0 & selected row
    m.ui_tick = 0;
    m.title_marquee_gen = 0;
    m.sel_marquee_gen = 0;
    var f0 = loon::Frame { .. };
    var s0: u8[>..] = [];
    assert(loon::begin(f0, 120, 34));
    kometa_tui::tui_paint(m, f0);
    loon::snapshot(f0, s0);
    assert(find(s0[..], "AlphaBravo") >= 0);
    assert(find(s0[..], "OmegaIn") >= 0 && find(s0[..], "...") >= 0);
    assert(find(s0[..], "FLAC · 48kHz") >= 0);
    assert(find(s0[..], "Source:") >= 0 && find(s0[..], "http://stream") >= 0);

    m.ui_tick = 102;
    var f1 = loon::Frame { .. };
    var s1: u8[>..] = [];
    assert(loon::begin(f1, 120, 34));
    kometa_tui::tui_paint(m, f1);
    loon::snapshot(f1, s1);
    assert(find(s1[..], "AlphaBravo") < 0);
    assert(find(s1[..], "Charlie") >= 0);
    assert(!kometa_tui::g_cover_cache.has_pixels);
}

fn test_screen3_queue_wheel_short_list_and_unfocused() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    kometa_tui::tui_queue_reset();
    m.show_welcome = false;
    m.screen = kometa_tui::TuiScreen.QueueSources;
    m.q_focus = kometa_tui::QueueSubFocus.FileBrowser;
    m.snap.volume = 0.8;

    var q_refs: kometa_ipc::QueueItemRef[8] = [kometa_ipc::QueueItemRef { .. }; 8];
    var q_lbls: u8[24][8]                   = [[0; 24]; 8];
    var q_uris: u8[32][8]                   = [[0; 32]; 8];
    for i in 8 {
        let lbl = str("ShortTrack ", i + 1);
        let uri = str("file:///music/s", i + 1, ".flac");
        q_lbls[i][..lbl.len].copy_from(lbl[..]);
        q_uris[i][..uri.len].copy_from(uri[..]);
        q_refs[i] = kometa_ipc::QueueItemRef {
            uri:         q_uris[i][..uri.len],
            label:       q_lbls[i][..lbl.len],
            duration_ms: 120000,
            is_stream:   false,
        };
    }
    var q_pkt = kometa_ipc::DaemonQueueText { .. };
    assert(kometa_ipc::ipc_encode_queue_text(55, 7, 8, q_refs[..], q_pkt));
    assert(kometa_tui::tui_queue_sync_text(q_pkt));
    m.snap.queue_count = 8;
    m.q_table.row = 7;

    var f = loon::Frame { .. };
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    assert(m.q_list_rect.height > 8);

    let wx = m.q_list_rect.x + 3;
    let wy = m.q_list_rect.y + 3;
    let wheel_up = str("\x1b[<64;", wx, ";", wy, "M");
    let wheel_dn = str("\x1b[<65;", wx, ";", wy, "M");
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        for _ in 3 { assert(loon_test::send(sess, wheel_up[..])); }
        for _ in 2 { assert(loon_test::send(sess, wheel_dn[..])); }
        assert(loon_test::send(sess, "q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.q_scroll == 0);
    assert(m.q_table.row == 6);
    assert(m.q_focus == kometa_tui::QueueSubFocus.FileBrowser);
    assert(m.snap.volume > 0.79 && m.snap.volume < 0.81);
}

fn test_eq_add_band_and_global_next_track() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.show_welcome = false;
    assert(m.snap.eq_mode == 0 && m.snap.eq_band_count == 2);

    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    // 'n' on EQ screen triggers Next Track (does NOT add a band); 'i', '+', and Insert add Peaking bands.
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "nq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_band_count == 2);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.Next));

    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "i+\x1b[2~q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_band_count == 5);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.EqSetBand));

    // Clicking [+ Add] pill on preset bar also adds a band
    var f = loon::Frame { .. };
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    assert(m.eq_add_btn_rect.width >= 7);
    let ax = m.eq_add_btn_rect.x + 2;
    let ay = m.eq_add_btn_rect.y + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", ax, ";", ay, "Mq")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.snap.eq_band_count == 6);
}

fn test_focus_screen_and_cover_click() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.show_welcome = false;
    m.screen = kometa_tui::TuiScreen.QueueSources;
    m.snap.duration_ms = 240000;
    m.snap.position_ms = 60000;
    m.vis.position_ms = 60000;

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    assert(loon::begin(f, 120, 35));
    kometa_tui::tui_paint(m, f);
    assert(m.q_cover_rect.width >= 6 && m.q_cover_rect.height >= 3);
    let cx = m.q_cover_rect.x + 2;
    let cy = m.q_cover_rect.y + 2;

    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 35 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", cx, ";", cy, "Mq")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.show_focus);

    assert(loon::begin(f, 120, 35));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "< Back") >= 0);
    assert(find(out[..], "[P] Sources") >= 0);
    assert(find(out[..], "Test FM") >= 0);
    assert(find(out[..], "[Shuffle]") >= 0 && find(out[..], "[Repeat]") >= 0);
    assert(find(out[..], "Vol: 72% 72%") < 0);

    let nr, ok_n = kometa_tui::g_ui_hits.rect_of("transport_next");
    assert(ok_n);
    let bx = m.focus_back_rect.x + 2;
    let by = m.focus_back_rect.y + 1;
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", nr.x + 2, ";", nr.y + 1, "M\x1b[<0;", bx, ";", by, "Mq")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.Next));
    assert(!m.show_focus);
}

fn test_sources_drawer_secret_masking_and_typing_suppression() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.show_welcome = false;

    let src_json = "{\"rev\":3,\"active\":\"soloist\",\"sources\":[{\"id\":\"soloist\",\"name\":\"Soloist\",\"version\":\"0.1.0\",\"status\":\"ready\",\"active\":true,\"attribution_label\":\"Powered by Soloist\",\"attribution_url\":\"https://soloist.example\",\"policy\":{\"allow_dvr\":false,\"allow_record\":false,\"allow_restream\":false,\"allow_crossfade\":false,\"require_attribution\":true},\"settings_schema\":[{\"key\":\"soloist_path\",\"label\":\"Binary Path\",\"type\":\"path\",\"required\":true,\"default\":\"\"},{\"key\":\"api_key\",\"label\":\"API Key\",\"type\":\"secret\",\"required\":true,\"default\":\"\"},{\"key\":\"auto_start\",\"label\":\"Auto Start\",\"type\":\"bool\",\"default\":true},{\"key\":\"quality\",\"label\":\"Quality\",\"type\":\"select\",\"default\":\"320k\",\"options\":[\"160k\",\"320k\"]},{\"key\":\"capture_device_id\",\"label\":\"Capture Dev\",\"type\":\"capture_device\",\"default\":\"\"}],\"saved_settings_masked\":{\"soloist_path\":\"C:/bin/soloist.exe\",\"api_key\":\"********\"}}]}";
    let dev_json = "{\"rev\":2,\"backend\":\"WASAPI\",\"active_output_id\":\"out-1\",\"active_capture_id\":\"cap-1\",\"output_devices\":[{\"id\":\"out-1\",\"name\":\"Studio DAC\",\"is_default\":true},{\"id\":\"out-2\",\"name\":\"Headphones\"}],\"capture_devices\":[{\"id\":\"cap-1\",\"name\":\"VB-Cable Input\",\"is_default\":true}]}";
    let ui_json = "{\"type\":\"plugin_ui\",\"id\":\"soloist\",\"revision\":1,\"root\":{\"kind\":\"col\",\"children\":[{\"kind\":\"text\",\"label\":\"Soloist Connected\",\"variant\":\"ok\"},{\"kind\":\"button\",\"id\":\"btn_pair\",\"label\":\"Pair Device\",\"action\":\"pair\"}]}}";

    assert(kometa_tui::tui_sources_decode_json(src_json, m.sources_cat));
    assert(kometa_tui::tui_devices_decode_json(dev_json, m.audio_devs));
    kometa_ipc::ipc_set_text8(m.plugin_ui.id[..], m.plugin_ui.id_len, "soloist");
    m.plugin_ui.revision = 1;
    kometa_ipc::ipc_set_text16(m.plugin_ui.data[..], m.plugin_ui.len, ui_json);

    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 35 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Pq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.show_sources_drawer);

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    assert(loon::begin(f, 120, 35));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Sources & Audio Devices") >= 0);
    assert(find(out[..], "Studio DAC") >= 0);
    assert(find(out[..], "VB-Cable Input") >= 0);
    assert(find(out[..], "DVR:OFF REC:OFF XF:OFF") >= 0);
    assert(find(out[..], "**** (saved)") >= 0);
    assert(find(out[..], "Soloist Connected") >= 0);
    assert(find(out[..], "[ Pair Device ]") >= 0);

    // Click secret input (`src_cfg:1`) -> typing `q12Pfz secret_raw_99` must NOT quit or toggle views!
    let sec_r, ok_sec = kometa_tui::g_ui_hits.rect_of("src_cfg:1");
    assert(ok_sec);
    let sx = sec_r.x + 1;
    let sy = sec_r.y + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", sx, ";", sy, "Mq12Pfz secret_raw_99\rq")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.show_sources_drawer && !m.show_focus && !m.zen_cassette);
    assert(m.screen == kometa_tui::TuiScreen.EqAnalysis);
    assert(kometa_ipc::ipc_text(m.sources_cat.settings[1].value[..], m.sources_cat.settings[1].value_len) == "q12Pfz secret_raw_99");

    // Paint while/after editing: raw secret text NEVER appears in frame output
    assert(loon::begin(f, 120, 35));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "secret_raw_99") < 0);
    assert(find(out[..], "********") >= 0);

    // Triggering [Save & Apply] + plugin_ui [Pair Device] records config & SourceUiAction cleanly
    let sv_r, ok_sv = kometa_tui::g_ui_hits.rect_of("src_save_cfg");
    let pr_r, ok_pr = kometa_tui::g_ui_hits.rect_of("btn_pair");
    assert(ok_sv && ok_pr);
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<0;", sv_r.x + 2, ";", sv_r.y + 1, "M\x1b[<0;", pr_r.x + 2, ";", pr_r.y + 1, "M\x1b[27uq")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_sources_drawer);
    assert(find(kometa_ipc::ipc_text(m.last_config_json[..], m.last_config_len), "q12Pfz secret_raw_99") >= 0);
    assert(m.sources_cat.settings[1].value_len == 0 && m.sources_cat.settings[1].has_saved);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SourceUiAction));
    assert(find(kometa_ipc::ipc_text(m.last_ui_action_json[..], m.last_ui_action_len), "\"action\":\"pair\"") >= 0);
}

fn test_external_source_policy_lockouts_and_clock() {
    var m = kometa_tui::TuiModel { .. };
    seed_demo_model(m);
    kometa_tui::tui_widgets_init();
    m.show_welcome = false;
    m.snap.ext_active = true;
    m.snap.ext_actions_mask = kometa_ipc::PLUGIN_ACT_PLAY | kometa_ipc::PLUGIN_ACT_NEXT;
    m.snap.policy_no_dvr = true;
    m.snap.policy_no_record = true;
    m.snap.policy_no_crossfade = true;
    m.snap.ext_pos_ms = 10000;
    m.snap.ext_dur_ms = 120000;
    m.snap.ext_sync_mono_ms = 5000;
    m.snap.ext_speed = 1.0;
    m.ext_clock_override_ms = 8000;
    m.vis.position_ms = 99999;

    assert(kometa_tui::model_effective_pos_ms(m) == 13000);
    assert(kometa_tui::cover_url_is_safe_https("https://i.scdn.co/image/abc"));
    assert(!kometa_tui::cover_url_is_safe_https("http://127.0.0.1/art.png"));
    assert(!kometa_tui::cover_url_is_safe_https("https://192.168.1.5/art.png"));

    m.rec_count = 0;
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 35 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "oOWN+3X}f\x1b[D nq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.RecordToggle));
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.SaveClip));
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.DeckSwap));
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.Prev));
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.SetVolumeRel));
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.QueueClear));
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.SetCrossfade));
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.SeekRelMs));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.Toggle));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.Next));
}

fn main() {
    test_fixed_width_formatters_and_dedup();
    test_responsive_renders();
    test_headless_interaction_session();
    test_presets_apo_paste_mouse_and_queue_cmds();
    test_step4_rec_clip_cue_and_swap();
    test_chrome_footer_eq_split_and_fader_drag();
    test_screen3_full_queue_reorder_and_wheel();
    test_screen3_file_browser_drives_filter_and_path();
    test_screen3_playlists_ui_and_crud();
    test_screen3_dsp_modal_and_splitters();
    test_screen3_marquee_utf8_and_now_playing_cover();
    test_screen3_queue_wheel_short_list_and_unfocused();
    test_eq_add_band_and_global_next_track();
    test_focus_screen_and_cover_click();
    test_sources_drawer_secret_masking_and_typing_suppression();
    test_external_source_policy_lockouts_and_clock();
    print("tui views tests ok\n");
}
