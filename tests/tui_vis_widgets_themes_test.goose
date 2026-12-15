// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui vis widgets and themes tests ok
import std;
import os;
import loon from "nicodes/loon@v0.7.1";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";
import kometa_tui from "../tui";

fn seed_widget_model(m: kometa_tui::TuiModel&) {
    kometa_tui::model_init(m);
    m.offline_mode = true;
    m.screen = kometa_tui::TuiScreen.Visualizer;
    var snap = kometa_ipc::DaemonStateSnapshot {
        state_ver:     1,
        playing:       true,
        volume:        0.75,
        playback_rate: 1.0,
        sample_rate:   48000,
        channels:      2,
        duration_ms:   120000,
        position_ms:   30000,
        ..
    };
    kometa_ipc::ipc_set_text8(snap.title, snap.title_len, "Widgets Demo");
    kometa_ipc::ipc_set_text8(snap.format_name, snap.format_len, "FLAC");
    kometa_tui::model_sync_snapshot(m, snap);

    var vis = kometa_ipc::DaemonVisPacket {
        seq:         10,
        playing:     true,
        l_peak_db:   -6.0,
        r_peak_db:   -7.5,
        l_rms_db:    -14.0,
        r_rms_db:    -15.0,
        l_hold_db:   -4.0,
        r_hold_db:   -5.5,
        lufs_s_db:   -14.2,
        correlation: 0.72,
        balance:     -0.08,
        band_count:  64,
        scope_len:   64,
        gonio_len:   32,
        bass_energy: 180,
        mid_energy:  140,
        high_energy: 95,
        beat_pulse:  160,
        ..
    };
    for i in 64 {
        vis.levels_q[i] = ((40 + i * 3) % 245) as u8;
        vis.levels_l_q[i] = ((35 + i * 3) % 240) as u8;
        vis.levels_r_q[i] = ((25 + i * 3) % 235) as u8;
        vis.levels_mid_q[i] = ((45 + i * 2) % 230) as u8;
        vis.levels_side_q[i] = ((20 + i * 2) % 180) as u8;
        vis.peaks_q[i] = min(255, vis.levels_q[i] + 15);
        vis.scope_q[i] = (kometa_dsp::dsp_sin(i * 0.25) * 90.0) as! i8;
        vis.scope_r_q[i] = (kometa_dsp::dsp_cos(i * 0.25) * 75.0) as! i8;
    }
    for i in 32 {
        vis.gonio_x[i] = (kometa_dsp::dsp_sin(i * 0.2) * 80.0) as! i8;
        vis.gonio_y[i] = (kometa_dsp::dsp_cos(i * 0.2) * 80.0) as! i8;
    }
    kometa_tui::model_sync_vis(m, vis);
}

fn test_themes_builtin_load_and_sampling() {
    var reg = kometa_tui::TuiThemeRegistry { .. };
    kometa_tui::tui_theme_init_defaults(reg);
    assert(reg.count == 9);

    let expected: const u8[:][9] = [
        "Kometa Default",
        "Studio Reference",
        "Magma",
        "CRT Amber",
        "CRT Green",
        "Nord",
        "Gruvbox",
        "Tokyo Night",
        "Terminal Native",
    ];
    for i in 9 {
        assert(kometa_tui::tui_theme_name(reg.entries[i]) == expected[i]);
    }

    // Studio Reference: < -12 dB green (<0.80), -12..-3 dB yellow (0.80..0.95), > -3 dB red (>0.95)
    let studio .= reg.entries[1].palette;
    let px_low = kometa_tui::tui_theme_sample(studio, 0.50, kometa_tui::VisColorMode.Amplitude);
    let px_mid = kometa_tui::tui_theme_sample(studio, 0.88, kometa_tui::VisColorMode.Amplitude);
    let px_hi = kometa_tui::tui_theme_sample(studio, 0.98, kometa_tui::VisColorMode.Amplitude);
    assert(px_low.green > px_low.red && px_low.green > px_low.blue);
    assert(px_mid.red > 180 && px_mid.green > 150 && px_mid.blue < 90);
    assert(px_hi.red > 180 && px_hi.green < 90 && px_hi.blue < 90);

    // Terminal Native: transparent Surface pixel (alpha == 0) and loon::Color.Default chrome bg
    let native .= reg.entries[8].chrome;
    assert(native.use_terminal_palette);
    let bg_px = kometa_tui::tui_theme_surface_bg(native);
    assert(bg_px.alpha == 0);
    let st_nat = kometa_tui::tui_theme_chrome_styles(native);
    assert(st_nat.deck.bg == loon::Color.Default);
    assert(st_nat.surface.bg == loon::Color.Default);

    // Custom JSON loading via std::json + loon::parse_color, ignoring malformed JSON
    let tmp_dir = str(".lit/cache/themes_test_", kometa_ipc::proc_pid());
    let themes_dir = str(tmp_dir[..], "/themes");
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    let _ = make_dir(tmp_dir[..]);
    let _ = make_dir(themes_dir[..]);

    let custom_json = "{\"name\":\"Neon Mint\",\"chrome\":{\"bg_deck\":\"#050A0A\",\"accent\":\"#00FFAA\"},\"palette\":{\"color_mode\":\"amplitude\",\"peak\":\"#FFFFFF\",\"stops\":[{\"pos\":0.0,\"color\":\"#005544\"},{\"pos\":1.0,\"color\":\"#00FFAA\"}]}}";
    assert(write_file_atomic(str(themes_dir[..], "/custom.json"), custom_json));
    assert(write_file_atomic(str(themes_dir[..], "/broken.json"), "{bad json::["));

    let loaded_cnt = kometa_tui::tui_theme_load_dir(reg, themes_dir[..]);
    assert(loaded_cnt == 1);
    assert(reg.count == 10);
    assert(kometa_tui::tui_theme_name(reg.entries[9]) == "Neon Mint");
    assert(reg.entries[9].chrome.bg_deck == 0x050A0A);
    assert(reg.entries[9].chrome.accent == 0x00FFAA);
    let neon_px = kometa_tui::tui_theme_sample(reg.entries[9].palette, 1.0, kometa_tui::VisColorMode.Amplitude);
    assert(neon_px.green == 255 && neon_px.blue == 170);
}

fn test_client_history_ring_safety() {
    var m = kometa_tui::TuiModel { .. };
    kometa_tui::model_init(m);

    // Silence (-120 dBFS) and NaN values must not overflow or propagate NaN
    var zero: f64 = 0.0;
    let nan32 = (zero / zero) as f32;
    var v_sil = kometa_ipc::DaemonVisPacket {
        seq:         1,
        playing:     true,
        lufs_s_db:   -120.0,
        correlation: nan32,
        scope_len:   64,
        ..
    };
    kometa_tui::model_push_vis_hist(m, v_sil);
    assert(m.vis_hist_head == 1 && m.vis_hist_len == 1);
    assert(m.lufs_hist[0] == -1200);
    assert(m.corr_hist[0] == 0);

    var v_nan = kometa_ipc::DaemonVisPacket {
        seq:         2,
        playing:     true,
        lufs_s_db:   nan32,
        correlation: 1.5,
        scope_len:   64,
        ..
    };
    v_nan.scope_q[0] = -128;
    v_nan.scope_q[1] = 127;
    kometa_tui::model_push_vis_hist(m, v_nan);
    assert(m.vis_hist_head == 2 && m.vis_hist_len == 2);
    assert(m.lufs_hist[1] == -1200);
    assert(m.corr_hist[1] == 100);

    // 200 sequential frames wrap cleanly at capacity 128
    for k in 200 {
        var vf = kometa_ipc::DaemonVisPacket {
            seq:         (k + 3) as! u64,
            playing:     true,
            lufs_s_db:   -14.0,
            correlation: 0.5,
            scope_len:   64,
            bass_energy: 200,
            mid_energy:  120,
            high_energy: 60,
            ..
        };
        vf.scope_q[0] = -40;
        vf.scope_q[1] = 45;
        kometa_tui::model_push_vis_hist(m, vf);
    }
    assert(m.vis_hist_head == 202 && m.vis_hist_len == 128);

    // +/-Inf LUFS & correlation sanitize safely before i64 cast
    let pos_inf32 = (1.0 / zero) as f32;
    let neg_inf32 = (-1.0 / zero) as f32;
    var v_pinf = kometa_ipc::DaemonVisPacket {
        seq: 205, playing: true, lufs_s_db: pos_inf32, correlation: pos_inf32, scope_len: 64, ..
    };
    kometa_tui::model_push_vis_hist(m, v_pinf);
    assert(m.lufs_hist[202 % 128] == -1200 && m.corr_hist[202 % 128] == 0);
    var v_ninf = kometa_ipc::DaemonVisPacket {
        seq: 206, playing: true, lufs_s_db: neg_inf32, correlation: neg_inf32, scope_len: 64, ..
    };
    kometa_tui::model_push_vis_hist(m, v_ninf);
    assert(m.lufs_hist[203 % 128] == -1200 && m.corr_hist[203 % 128] == 0);
}

fn has_braille_cells(f: const loon::Frame&, box: loon::Rect) -> bool {
    for y in box.y..(box.y + box.height) {
        for x in box.x..(box.x + box.width) {
            let ch = loon::glyph_at(f, x, y);
            if ch.len == 3 && ch[0] == 0xE2 && (ch[1] >= 0xA0 && ch[1] <= 0xA3) {
                if !(ch[1] == 0xA0 && ch[2] == 0x80) { return true; }
            }
        }
    }
    return false;
}

fn test_all_widgets_render_and_degrade() {
    var m = kometa_tui::TuiModel { .. };
    seed_widget_model(m);
    for _ in 12 {
        m.vis.seq += 1;
        kometa_tui::model_push_vis_hist(m, m.vis);
    }
    kometa_tui::tui_widgets_init();

    var f_big = loon::Frame { .. };
    var f_tiny = loon::Frame { .. };
    var out: u8[>..] = [];

    for wi in kometa_tui::VIS_WIDGET_COUNT {
        let w = kometa_tui::vis_widget_from_i64(wi);
        var node = kometa_tui::VisSplitNode {
            kind:   kometa_tui::VisNodeKind.Leaf,
            widget: w,
            ..
        };
        assert(loon::begin(f_big, 120, 32));
        kometa_tui::tui_draw_vis_widget(f_big, loon::Rect { 0, 0, 120, 32 }, node, m, true);
        loon::snapshot(f_big, out);
        assert(out.len > 0);
        if w == kometa_tui::VisWidgetKind.SpecBars {
            assert(find(out[..], "0") >= 0);
            assert(find(out[..], "-60") >= 0);
        } else if w == kometa_tui::VisWidgetKind.Goniometer {
            assert(find(out[..], "L") >= 0);
            assert(find(out[..], "R") >= 0);
            assert(find(out[..], "M") >= 0);
        }

        assert(loon::begin(f_tiny, 14, 4));
        kometa_tui::tui_draw_vis_widget(f_tiny, loon::Rect { 0, 0, 14, 4 }, node, m, false);
        loon::snapshot(f_tiny, out);
        assert(out.len > 0);
    }

    // SpecBars surface modes (Solid/Gapped/LED/Mirrored)
    var snode = kometa_tui::VisSplitNode {
        kind:   kometa_tui::VisNodeKind.Leaf,
        widget: kometa_tui::VisWidgetKind.SpecBars,
        ..
    };
    for sm in 4 {
        snode.surface_mode = sm as! u8;
        assert(loon::begin(f_big, 80, 20));
        kometa_tui::tui_draw_vis_widget(f_big, loon::Rect { 0, 0, 80, 20 }, snode, m, false);
    }

    // Scope auto-gain non-empty waveform for -14 dBFS signal (~25/127 peak)
    var ms = kometa_tui::TuiModel { .. };
    seed_widget_model(ms);
    for i in 64 {
        ms.vis.scope_q[i] = (kometa_dsp::dsp_sin(i * 0.35) * 25.0) as! i8;
        ms.vis.scope_r_q[i] = 0;
    }
    var sc_node = kometa_tui::VisSplitNode {
        kind:   kometa_tui::VisNodeKind.Leaf,
        widget: kometa_tui::VisWidgetKind.Oscilloscope,
        ..
    };
    assert(loon::begin(f_big, 60, 16));
    kometa_tui::tui_draw_vis_widget(f_big, loon::Rect { 0, 0, 60, 16 }, sc_node, ms, false);
    assert(has_braille_cells(f_big, loon::Rect { 1, 1, 58, 14 }));
}

fn test_picker_hotkeys_drag_reset_and_persistence() {
    var m = kometa_tui::TuiModel { .. };
    seed_widget_model(m);
    m.vis_layout.drag_div_idx = 0;

    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };

    // 't' cycles theme, 'w' opens picker on Widget tab & resets drag_div_idx
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "twq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.active_theme == 1);
    assert(m.show_vis_picker);
    assert(m.vis_picker_tab == 0);
    assert(m.vis_layout.drag_div_idx == -1);

    // Picker modal paints cleanly
    var fm = loon::Frame { .. };
    var mout: u8[>..] = [];
    assert(loon::begin(fm, 120, 34));
    kometa_tui::tui_paint(m, fm);
    loon::snapshot(fm, mout);
    assert(find(mout[..], "Widget") >= 0);
    assert(find(mout[..], "Layout") >= 0);
    assert(find(mout[..], "Theme") >= 0);

    // 'Esc' closes picker; 'T' opens Theme tab directly; 'j' + 'a' applies per-pane palette_ovr; 'Esc' closes
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[27uTja\x1b[27uq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_vis_picker);
    assert(m.vis_picker_tab == 2);
    let al = m.vis_layout.active_leaf;
    assert(m.vis_layout.nodes[al].palette_ovr >= 0);

    // Save & reload tui_vis.json preserves active theme and per-pane palette_ovr
    let tmp_dir = str(".lit/cache/vis_themes_cfg_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    let _ = make_dir(tmp_dir[..]);
    let cfg_path = str(tmp_dir[..], "/tui_vis.json");
    assert(kometa_tui::vis_layout_save_json(m.vis_layout, cfg_path[..]));

    var m2 = kometa_tui::TuiModel { .. };
    kometa_tui::model_init(m2);
    assert(kometa_tui::vis_layout_load_json(m2.vis_layout, cfg_path[..]));
    kometa_tui::tui_sync_theme_from_layout(m2);
    assert(m2.active_theme == 1);
    assert(m2.vis_layout.nodes[m2.vis_layout.active_leaf].palette_ovr == m.vis_layout.nodes[al].palette_ovr);

    // Terminal Native theme paints deck & surface cells with loon::Color.Default
    kometa_tui::tui_set_active_theme(m2, 8);
    var f_nat = loon::Frame { .. };
    assert(loon::begin(f_nat, 100, 30));
    kometa_tui::tui_paint(m2, f_nat);
    let c_hdr, ok_hdr = loon::cell_at(f_nat, 2, 0);
    let c_deck, ok_deck = loon::cell_at(f_nat, 5, 5);
    assert(ok_hdr && ok_deck);
    assert(c_hdr.style.bg == loon::Color.Default && c_deck.style.bg == loon::Color.Default);

    // Switching screens resets drag_div_idx; QueueSources preserves 'w'/'t', Visualizer 'S'/'Z' cycle style/gain
    m.vis_layout.drag_div_idx = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "SZ3wtq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.drag_div_idx == -1);
    assert(m.vis_layout.nodes[al].surface_mode == 1);
    assert(m.vis_layout.nodes[al].zoom_gain == 1);
    assert(!m.snap.pitch_preserve);
    assert(m.snap.silence_trim);
}

fn test_fix_round1_regressions() {
    var m = kometa_tui::TuiModel { .. };
    seed_widget_model(m);
    kometa_tui::tui_widgets_init();
    var f = loon::Frame { .. };
    var out: u8[>..] = [];

    // 1. SpecStereo tiny boxes (14x3 -> ph==2, 14x4 -> ph==4) never out-of-bounds
    var ss_node = kometa_tui::VisSplitNode {
        kind:   kometa_tui::VisNodeKind.Leaf,
        widget: kometa_tui::VisWidgetKind.SpecStereo,
        ..
    };
    assert(loon::begin(f, 14, 3));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 14, 3 }, ss_node, m, false);
    assert(loon::begin(f, 14, 4));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 14, 4 }, ss_node, m, false);

    // 2. VisColorMode.Frequency samples by bin index + TapeDeck honors palette_ovr
    var freq_pal = kometa_tui::tui_theme_get(0).palette;
    freq_pal.color_mode = kometa_tui::VisColorMode.Frequency;
    let c_lo = kometa_tui::tui_theme_sample_band(freq_pal, 0.5, 0, 64);
    let c_hi = kometa_tui::tui_theme_sample_band(freq_pal, 0.5, 63, 64);
    assert(c_lo.red != c_hi.red || c_lo.green != c_hi.green || c_lo.blue != c_hi.blue);

    var td_node = kometa_tui::VisSplitNode {
        kind:        kometa_tui::VisNodeKind.Leaf,
        widget:      kometa_tui::VisWidgetKind.TapeDeck,
        palette_ovr: 1,
        ..
    };
    assert(loon::begin(f, 60, 22));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 22 }, td_node, m, false);
    loon::snapshot(f, out);
    assert(find(out[..], "Rave Glow Spectrum") >= 0);

    // 3. Multi-pane Oscilloscope preserves previous-frame trail across multiple panes
    var sc_node = kometa_tui::VisSplitNode {
        kind:   kometa_tui::VisNodeKind.Leaf,
        widget: kometa_tui::VisWidgetKind.Oscilloscope,
        ..
    };
    m.vis.seq = 100;
    for i in 64 { m.vis.scope_q[i] = 20; }
    assert(loon::begin(f, 60, 14));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 14 }, sc_node, m, false);
    m.vis.seq = 101;
    for i in 64 { m.vis.scope_q[i] = 90; }
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 14 }, sc_node, m, false);
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 14 }, sc_node, m, false);
    assert(kometa_tui::g_vis_scratch.prev_scope_seq == 101);
    assert(kometa_tui::g_vis_scratch.prev_scope[0] == 20);
    assert(kometa_tui::g_vis_scratch.curr_scope[0] == 90);

    // 4. Help overlay documents S Style, Z Zoom, and (/) PgUp/PgDn Plugin/Milk
    m.show_help = true;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "S Style") >= 0 && find(out[..], "Z Zoom") >= 0);
    assert(find(out[..], "(/) PgUp/PgDn Plugin/Milk") >= 0);
    m.show_help = false;

    // 5. Mouse events while picker open do not bleed into vu_analog, volume, or layout beneath
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    let init_vol = m.snap.volume;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        // Click inside modal (30,12), WheelDown scrolls picker (not volume), click meter_mode_rect (105,4) closes picker without toggling vu_analog
        assert(loon_test::send(sess, "T\x1b[<0;30;12M\x1b[<65;50;15M\x1b[<0;105;4Mq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_vis_picker);
    assert(!m.vu_analog);
    assert(abs(m.snap.volume - init_vol) < 0.001);

    // Clicking tab bar at 0-based my==2 (SGR y=3) while picker open switches screen and clears show_vis_picker
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "T\x1b[<0;30;3Mq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_vis_picker);
    assert(m.screen == kometa_tui::TuiScreen.QueueSources);

    // 6. Stop snapshot clears vis_hist via model_clear_vis_hist
    assert(m.vis_hist_len > 0);
    var stop_snap = m.snap;
    stop_snap.playing = false;
    kometa_tui::model_sync_snapshot(m, stop_snap);
    assert(m.vis_hist_len == 0 && m.vis_hist_head == 0);
}

fn test_color_modes_stereo_trail_mono() {
    var m = kometa_tui::TuiModel { .. };
    seed_widget_model(m);
    kometa_tui::tui_widgets_init();
    kometa_tui::tui_theme_ensure_init();

    // Multi-stop Mono (CRT Amber has 4 stops) scales luminance along top stop
    let amber = kometa_tui::tui_theme_get(3).palette;
    let m0 = kometa_tui::tui_theme_sample(amber, 0.0, kometa_tui::VisColorMode.Mono);
    let mm = kometa_tui::tui_theme_sample(amber, 0.5, kometa_tui::VisColorMode.Mono);
    let m1 = kometa_tui::tui_theme_sample(amber, 1.0, kometa_tui::VisColorMode.Mono);
    assert(m1.red > mm.red && mm.red > m0.red);
    assert(m1.green > mm.green && mm.green > m0.green);
    assert(m1.red >= m1.green && m1.green > m1.blue);

    // TrailAge ramps dimmed trail -> trail_rgb -> peak_rgb
    var base_pal = kometa_tui::tui_theme_get(0).palette;
    let t0 = kometa_tui::tui_theme_sample(base_pal, 0.0, kometa_tui::VisColorMode.TrailAge);
    let tm = kometa_tui::tui_theme_sample(base_pal, 0.5, kometa_tui::VisColorMode.TrailAge);
    let t1 = kometa_tui::tui_theme_sample(base_pal, 1.0, kometa_tui::VisColorMode.TrailAge);
    assert(t1 == loon::pixel(base_pal.peak_rgb));
    assert(tm == loon::pixel(base_pal.trail_rgb));
    assert(t0.blue < tm.blue);

    // StereoPhase maps antiphase warm -> neutral peak_rgb -> cool in-phase
    let s0 = kometa_tui::tui_theme_sample(base_pal, 0.0, kometa_tui::VisColorMode.StereoPhase);
    let sm = kometa_tui::tui_theme_sample(base_pal, 0.5, kometa_tui::VisColorMode.StereoPhase);
    let s1 = kometa_tui::tui_theme_sample(base_pal, 1.0, kometa_tui::VisColorMode.StereoPhase);
    assert(s0.red > s0.blue);
    assert(sm == loon::pixel(base_pal.peak_rgb));
    assert(s1.blue > s1.red);

    // Band sampler honors StereoPhase and TrailAge parameters
    base_pal.color_mode = kometa_tui::VisColorMode.StereoPhase;
    let b_anti = kometa_tui::tui_theme_sample_band(base_pal, 0.5, 0, 64, 0.0, 1.0);
    let b_in = kometa_tui::tui_theme_sample_band(base_pal, 0.5, 0, 64, 1.0, 1.0);
    assert(b_anti.red > b_anti.blue && b_in.blue > b_in.red);

    // Render Goniometer, Oscilloscope, PhaseRadar, SpecBars, Waterfall under each mode
    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    let modes: kometa_tui::VisColorMode[3] = [
        kometa_tui::VisColorMode.StereoPhase,
        kometa_tui::VisColorMode.TrailAge,
        kometa_tui::VisColorMode.Mono,
    ];
    let wids: kometa_tui::VisWidgetKind[5] = [
        kometa_tui::VisWidgetKind.Goniometer,
        kometa_tui::VisWidgetKind.Oscilloscope,
        kometa_tui::VisWidgetKind.PhaseRadar,
        kometa_tui::VisWidgetKind.SpecBars,
        kometa_tui::VisWidgetKind.Waterfall,
    ];
    for mi in 3 {
        let th_idx = if mi == 2 { 3 } else { 0 };
        kometa_tui::g_theme_reg.entries[9] = kometa_tui::tui_theme_get(th_idx);
        kometa_tui::g_theme_reg.entries[9].palette.color_mode = modes[mi];
        if kometa_tui::g_theme_reg.count < 10 { kometa_tui::g_theme_reg.count = 10; }
        for wi in 5 {
            var nd = kometa_tui::VisSplitNode {
                kind: kometa_tui::VisNodeKind.Leaf, widget: wids[wi], palette_ovr: 9, ..
            };
            assert(loon::begin(f, 60, 18));
            kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 18 }, nd, m, true);
            loon::snapshot(f, out);
            assert(out.len > 0);
        }
    }
}

fn test_reactive_art_pause_picker_filter_and_axis_spacing() {
    var m = kometa_tui::TuiModel { .. };
    seed_widget_model(m);
    m.screen = kometa_tui::TuiScreen.Visualizer;
    m.snap.playing = true;
    m.snap.paused = false;
    kometa_tui::tui_widgets_init();
    kometa_tui::g_wasm_reg.count = 0;
    kometa_tui::g_milk_reg.count = 0;

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    let ra_node = kometa_tui::VisSplitNode {
        kind:   kometa_tui::VisNodeKind.Leaf,
        widget: kometa_tui::VisWidgetKind.ReactiveArt,
        ..
    };

    // Active playback renders pixels without "Paused" / "Silence"
    assert(loon::begin(f, 60, 18));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 18 }, ra_node, m, true);
    loon::snapshot(f, out);
    assert(find(out[..], "Paused") < 0 && find(out[..], "Silence") < 0);

    // Paused track stops Reactive Art animation and draws "Paused"
    m.snap.paused = true;
    assert(loon::begin(f, 60, 18));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 18 }, ra_node, m, true);
    loon::snapshot(f, out);
    assert(find(out[..], "Paused") >= 0);

    // Zero audio energy renders "Silence" instead of a 0.45-brightness floor
    m.snap.paused = false;
    m.vis = kometa_ipc::DaemonVisPacket { playing: true, .. };
    assert(loon::begin(f, 60, 18));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 18 }, ra_node, m, true);
    loon::snapshot(f, out);
    assert(find(out[..], "Silence") >= 0);

    // Narrow spectrum panel (w=48) never overlaps 10kHz and 20kHz
    let sp_node = kometa_tui::VisSplitNode {
        kind:   kometa_tui::VisNodeKind.Leaf,
        widget: kometa_tui::VisWidgetKind.SpecBars,
        ..
    };
    assert(loon::begin(f, 48, 14));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 48, 14 }, sp_node, m, false);
    loon::snapshot(f, out);
    assert(find(out[..], "10kHz20kHz") < 0 && find(out[..], "1020kHz") < 0);

    // Picker omits TapeDeck and redundant MetersTile while rail is visible, then exposes MetersTile when rail is hidden
    m.last_area_w = 120;
    m.vis_layout.show_meter_rail = true;
    let cnt_with_rail = kometa_tui::tui_vis_picker_count_for(m, 0);
    kometa_tui::tui_open_vis_picker(m, 0);
    m.vis_picker_sel = 0;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_draw_vis_picker_modal(f, loon::Rect { 0, 0, 120, 34 }, m);
    loon::snapshot(f, out);
    assert(find(out[..], "Tape Deck") < 0);
    assert(find(out[..], "Meters Tile") < 0);
    assert(find(out[..], "WASM Plugin [empty: plugins/]") >= 0);

    m.vis_layout.show_meter_rail = false;
    let cnt_no_rail = kometa_tui::tui_vis_picker_count_for(m, 0);
    assert(cnt_no_rail == cnt_with_rail + 1);
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_draw_vis_picker_modal(f, loon::Rect { 0, 0, 120, 34 }, m);
    loon::snapshot(f, out);
    assert(find(out[..], "Meters Tile") >= 0);

    // Cycling 'm' never lands on TapeDeck, visible MetersTile, or empty plugin/milk slots
    m.show_vis_picker = false;
    m.vis_layout.show_meter_rail = true;
    let al = m.vis_layout.active_leaf;
    for _ in kometa_tui::VIS_WIDGET_COUNT {
        assert(kometa_tui::tui_cycle_active_vis_widget(m, 1));
        let cur = m.vis_layout.nodes[al].widget;
        assert(cur != kometa_tui::VisWidgetKind.TapeDeck);
        assert(cur != kometa_tui::VisWidgetKind.MetersTile);
        assert(cur != kometa_tui::VisWidgetKind.WasmPlugin);
        assert(cur != kometa_tui::VisWidgetKind.MilkDropSlot);
    }
}

fn main() {
    test_themes_builtin_load_and_sampling();
    test_client_history_ring_safety();
    test_all_widgets_render_and_degrade();
    test_picker_hotkeys_drag_reset_and_persistence();
    test_fix_round1_regressions();
    test_color_modes_stereo_trail_mono();
    test_reactive_art_pause_picker_filter_and_axis_spacing();
    print("tui vis widgets and themes tests ok\n");
}
