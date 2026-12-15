// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui vis layout tests ok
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

fn seed_vis_model(m: kometa_tui::TuiModel&) {
    kometa_tui::model_init(m);
    m.offline_mode = true;
    m.screen = kometa_tui::TuiScreen.Visualizer;
    var snap = kometa_ipc::DaemonStateSnapshot {
        state_ver:     1,
        playing:       true,
        volume:        0.5,
        playback_rate: 1.0,
        sample_rate:   48000,
        channels:      2,
        duration_ms:   60000,
        ..
    };
    kometa_ipc::ipc_set_text8(snap.title, snap.title_len, "Layout Deck");
    kometa_tui::model_sync_snapshot(m, snap);

    var vis = kometa_ipc::DaemonVisPacket {
        seq:         3,
        playing:     true,
        l_peak_db:   -8.0,
        r_peak_db:   -8.5,
        lufs_s_db:   -14.0,
        correlation: 0.85,
        band_count:  64,
        scope_len:   64,
        gonio_len:   32,
        ..
    };
    for i in 64 {
        vis.levels_q[i] = ((i * 2) % 200) as u8;
        vis.scope_q[i] = (((i % 8) - 4) * 16) as i8;
    }
    for i in 32 {
        vis.gonio_x[i] = (((i % 6) - 3) * 20) as i8;
        vis.gonio_y[i] = (((i % 6) - 3) * 20) as i8;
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

fn assert_rects_cover_exact(st: const kometa_tui::VisLayoutState&, area: loon::Rect, expected_leaves: i64) {
    var count:    i64            = 0;
    var area_sum: i64            = 0;
    var rects:    loon::Rect[17] = [loon::Rect { .. }; 17];
    for i in kometa_tui::VIS_MAX_NODES {
        if st.nodes[i].kind == kometa_tui::VisNodeKind.Leaf {
            let r = st.leaf_rects[i];
            assert(r.width > 0 && r.height > 0);
            assert(r.x >= area.x && r.y >= area.y);
            assert(r.x + r.width <= area.x + area.width);
            assert(r.y + r.height <= area.y + area.height);
            for j in count {
                let ov = loon::intersect(rects[j], r);
                assert(ov.width == 0 || ov.height == 0);
            }
            rects[count] = r;
            count += 1;
            area_sum += (r.width as i64) * r.height;
        }
    }
    assert(count == expected_leaves);
    assert(area_sum == (area.width as i64) * area.height);
}

fn test_presets_and_tree_limits() {
    var st = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(st);
    let area = loon::Rect { 0, 3, 98, 28 };
    kometa_tui::vis_layout_compute_rects(st, area);

    // Default HeroTop: top + 2 bottom leaves (SpecBars / Oscilloscope / Goniometer)
    assert(st.preset == kometa_tui::VisLayoutPreset.HeroTop);
    assert_rects_cover_exact(st, area, 3);
    var seen_spec = false;
    var seen_scope = false;
    var seen_gonio = false;
    var top_y: i32 = 999;
    for i in kometa_tui::VIS_MAX_NODES {
        if st.nodes[i].kind == kometa_tui::VisNodeKind.Leaf {
            if st.nodes[i].widget == kometa_tui::VisWidgetKind.SpecBars {
                seen_spec = true;
                top_y = st.leaf_rects[i].y;
                assert(st.leaf_rects[i].width == area.width);
            } else if st.nodes[i].widget == kometa_tui::VisWidgetKind.Oscilloscope {
                seen_scope = true;
            } else if st.nodes[i].widget == kometa_tui::VisWidgetKind.Goniometer {
                seen_gonio = true;
            }
        }
    }
    assert(seen_spec && seen_scope && seen_gonio && top_y == area.y);

    // Grid2x2 -> 4 leaves, Grid3x3 -> 9 leaves
    kometa_tui::vis_layout_apply_preset(st, kometa_tui::VisLayoutPreset.Grid2x2);
    kometa_tui::vis_layout_compute_rects(st, area);
    assert_rects_cover_exact(st, area, 4);

    kometa_tui::vis_layout_apply_preset(st, kometa_tui::VisLayoutPreset.Grid3x3);
    kometa_tui::vis_layout_compute_rects(st, area);
    assert_rects_cover_exact(st, area, 9);

    // Narrow Grid3x3 never panics and still partitions cleanly
    let tiny = loon::Rect { 0, 0, 30, 12 };
    kometa_tui::vis_layout_compute_rects(st, tiny);
    assert_rects_cover_exact(st, tiny, 9);

    // Splitting from Solo1x1 stops at 9 leaves; closing stops at 1 leaf
    kometa_tui::vis_layout_apply_preset(st, kometa_tui::VisLayoutPreset.Solo1x1);
    kometa_tui::vis_layout_compute_rects(st, area);
    assert_rects_cover_exact(st, area, 1);

    for k in 8 {
        let ax = if k % 2 == 0 { loon::Axis.Horizontal } else { loon::Axis.Vertical };
        assert(kometa_tui::vis_layout_split(st, ax));
    }
    assert(!kometa_tui::vis_layout_split(st, loon::Axis.Horizontal));
    kometa_tui::vis_layout_compute_rects(st, area);
    assert_rects_cover_exact(st, area, 9);

    for _ in 8 {
        assert(kometa_tui::vis_layout_close(st));
    }
    assert(!kometa_tui::vis_layout_close(st));
    kometa_tui::vis_layout_compute_rects(st, area);
    assert_rects_cover_exact(st, area, 1);
}

fn test_mouse_drag_clamp_and_dblclick_reset() {
    var st = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(st);
    kometa_tui::vis_layout_apply_preset(st, kometa_tui::VisLayoutPreset.DualCol);
    let area = loon::Rect { 0, 0, 100, 30 };
    kometa_tui::vis_layout_compute_rects(st, area);
    assert(st.divider_count == 1);

    let div = st.dividers[0];
    let root_node = st.root_idx;
    assert(st.nodes[root_node].ratio_q10 == 512);
    assert(div.rect.width >= 2);

    // Drag divider right within bounds
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: div.rect.x, y: 10, action: loon_terminal::MouseAction.Press, button: loon_terminal::MouseButton.Left, ..
    }, 100));
    assert(st.drag_div_idx == 0);
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: div.rect.x + 25, y: 10, action: loon_terminal::MouseAction.Move, button: loon_terminal::MouseButton.Left, ..
    }, 102));
    assert(st.nodes[root_node].ratio_q10 > 700);
    assert(st.dirty_save);

    // Drag past extreme right edge: right child must clamp >= 12 cols
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: 150, y: 10, action: loon_terminal::MouseAction.Move, button: loon_terminal::MouseButton.Left, ..
    }, 104));
    let left_idx = st.nodes[root_node].left;
    let right_idx = st.nodes[root_node].right;
    assert(st.leaf_rects[left_idx].width >= 12);
    assert(st.leaf_rects[right_idx].width >= 12);

    // Release outside bounds clears drag state
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: -10, y: -5, action: loon_terminal::MouseAction.Release, button: loon_terminal::MouseButton.Left, ..
    }, 106));
    assert(st.drag_div_idx == -1);

    // Subsequent single press after slow drag must NOT double-click reset
    let cur_div = st.dividers[0];
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: cur_div.rect.x, y: 10, action: loon_terminal::MouseAction.Press, button: loon_terminal::MouseButton.Left, ..
    }, 110));
    assert(st.nodes[root_node].ratio_q10 > 700);
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: cur_div.rect.x, y: 10, action: loon_terminal::MouseAction.Release, button: loon_terminal::MouseButton.Left, ..
    }, 111));

    // Double-click within <= 25 ticks resets ratio_q10 == 512
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: cur_div.rect.x, y: 10, action: loon_terminal::MouseAction.Press, button: loon_terminal::MouseButton.Left, ..
    }, 200));
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: cur_div.rect.x, y: 10, action: loon_terminal::MouseAction.Release, button: loon_terminal::MouseButton.Left, ..
    }, 202));
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: cur_div.rect.x, y: 10, action: loon_terminal::MouseAction.Press, button: loon_terminal::MouseButton.Left, ..
    }, 220));
    assert(st.nodes[root_node].ratio_q10 == 512);
    assert(st.drag_div_idx == -1);

    // Vertical split clamps children to >= 4 rows
    kometa_tui::vis_layout_apply_preset(st, kometa_tui::VisLayoutPreset.DualRow);
    let small_v = loon::Rect { 0, 0, 40, 12 };
    kometa_tui::vis_layout_compute_rects(st, small_v);
    let vdiv = st.dividers[0];
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: 10, y: vdiv.rect.y, action: loon_terminal::MouseAction.Press, button: loon_terminal::MouseButton.Left, ..
    }, 300));
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: 10, y: 0, action: loon_terminal::MouseAction.Move, button: loon_terminal::MouseButton.Left, ..
    }, 302));
    let top_i = st.nodes[st.root_idx].left;
    let bot_i = st.nodes[st.root_idx].right;
    assert(st.leaf_rects[top_i].height >= 4 && st.leaf_rects[bot_i].height >= 4);
    assert(kometa_tui::vis_layout_handle_mouse(st, loon_terminal::Mouse {
        x: 10, y: 0, action: loon_terminal::MouseAction.Release, button: loon_terminal::MouseButton.Left, ..
    }, 304));
}

fn test_solo_focus_swap_and_json_roundtrip() {
    var st = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(st);
    let area = loon::Rect { 0, 3, 98, 28 };
    kometa_tui::vis_layout_compute_rects(st, area);

    // Solo zoom expands active leaf to full deck and toggles back
    let orig_active = st.active_leaf;
    assert(kometa_tui::vis_layout_toggle_solo(st));
    assert(st.solo_zoom);
    kometa_tui::vis_layout_compute_rects(st, area);
    assert(st.leaf_rects[orig_active] == area);
    assert(st.divider_count == 0);

    assert(kometa_tui::vis_layout_toggle_solo(st));
    assert(!st.solo_zoom);
    kometa_tui::vis_layout_compute_rects(st, area);
    assert_rects_cover_exact(st, area, 3);

    // Focus navigation + resize + swap + widget cycle
    assert(kometa_tui::vis_layout_focus_dir(st, 0, 1));
    assert(st.active_leaf != orig_active);
    let bot_leaf = st.active_leaf;
    let prev_widget = st.nodes[bot_leaf].widget;
    assert(kometa_tui::vis_layout_cycle_widget(st, 1));
    assert(st.nodes[bot_leaf].widget != prev_widget);
    let changed_widget = st.nodes[bot_leaf].widget;
    assert(kometa_tui::vis_layout_swap_next(st));
    assert(st.active_leaf != bot_leaf);
    assert(st.nodes[st.active_leaf].widget == changed_widget);

    assert(kometa_tui::vis_layout_resize_active(st, 1, 0));
    assert(kometa_tui::vis_layout_reset_active_split(st));

    // Toggle meter rail off and save/load JSON roundtrip
    st.show_meter_rail = false;
    st.meter_rail_width = 28;
    let tmp_dir = str(".lit/cache/vis_layout_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    let _ = make_dir(tmp_dir[..]);
    let cfg_path = str(tmp_dir[..], "/tui_vis.json");
    assert(kometa_tui::vis_layout_save_json(st, cfg_path[..]));

    var loaded = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(loaded);
    assert(kometa_tui::vis_layout_load_json(loaded, cfg_path[..]));
    assert(!loaded.show_meter_rail);
    assert(loaded.meter_rail_width == 28);
    assert(loaded.active_leaf == st.active_leaf);
    assert(loaded.nodes[loaded.active_leaf].widget == changed_widget);
    kometa_tui::vis_layout_compute_rects(loaded, area);
    assert_rects_cover_exact(loaded, area, 3);

    // Corrupt JSON fails cleanly without clobbering state
    let bad_path = str(tmp_dir[..], "/bad_vis.json");
    assert(write_file_atomic(bad_path[..], "{\"root_idx\":99,\"nodes\":[]}"));
    assert(!kometa_tui::vis_layout_load_json(loaded, bad_path[..]));
    assert(!loaded.show_meter_rail);
}

fn test_screen3_prefs_json_compat_and_clamp() {
    let tmp_dir = str(".lit/cache/vis_s3_prefs_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    let _ = make_dir(tmp_dir[..]);

    var st = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(st);
    assert(st.q_split_pct == 54 && st.q_right_split_pct == 42 && st.last_browser_dir_len == 0);

    st.q_split_pct = 63;
    st.q_right_split_pct = 31;
    let dir_s = "C:\\Users\\Demo\\Музыка\\Set \"A\"";
    kometa_ipc::ipc_set_text16(st.last_browser_dir, st.last_browser_dir_len, dir_s);
    let cfg_path = str(tmp_dir[..], "/tui_vis_s3.json");
    assert(kometa_tui::vis_layout_save_json(st, cfg_path[..]));

    var m = kometa_tui::TuiModel { .. };
    kometa_tui::model_init(m);
    assert(kometa_tui::vis_layout_load_json(m.vis_layout, cfg_path[..]));
    assert(m.vis_layout.q_split_pct == 63);
    assert(m.vis_layout.q_right_split_pct == 31);
    assert(kometa_ipc::ipc_text(m.vis_layout.last_browser_dir, m.vis_layout.last_browser_dir_len) == dir_s);
    kometa_tui::model_sync_prefs_from_layout(m);
    assert(m.q_split_pct == 63 && m.q_right_split_pct == 31);
    assert(kometa_ipc::ipc_text(m.browser_dir, m.browser_dir_len) == dir_s);

    // Out-of-range split values clamp cleanly on load (25..75 and 20..70)
    let clamp_path = str(tmp_dir[..], "/clamp_vis.json");
    assert(write_file_atomic(
        clamp_path[..],
        "{\"version\":1,\"preset\":0,\"root_idx\":0,\"active_leaf\":0,\"q_split_pct\":5,\"q_right_split_pct\":99,\"nodes\":[{\"kind\":2,\"axis\":0,\"ratio_q10\":512,\"left\":-1,\"right\":-1,\"parent\":-1,\"widget\":0}]}",
    ));
    var clamped = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(clamped);
    assert(kometa_tui::vis_layout_load_json(clamped, clamp_path[..]));
    assert(clamped.q_split_pct == 25 && clamped.q_right_split_pct == 70);

    // Legacy JSON without Screen-3 fields loads cleanly with defaults
    let legacy_path = str(tmp_dir[..], "/legacy_vis.json");
    assert(write_file_atomic(
        legacy_path[..],
        "{\"version\":1,\"preset\":0,\"root_idx\":0,\"active_leaf\":0,\"nodes\":[{\"kind\":2,\"axis\":0,\"ratio_q10\":512,\"left\":-1,\"right\":-1,\"parent\":-1,\"widget\":0}]}",
    ));
    var legacy = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(legacy);
    assert(kometa_tui::vis_layout_load_json(legacy, legacy_path[..]));
    assert(legacy.q_split_pct == 54 && legacy.q_right_split_pct == 42 && legacy.last_browser_dir_len == 0);
}

fn test_tui_integration_rail_telemetry_and_hotkeys() {
    var m = kometa_tui::TuiModel { .. };
    seed_vis_model(m);
    kometa_tui::tui_widgets_init();

    // Rail visible -> no Tap: in bottom telemetry; press 'M' -> rail collapses and Tap: appears
    var f = loon::Frame { .. };
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    var out:     u8[>..] = [];
    var tel_out: u8[>..] = [];
    loon::snapshot(f, out);
    assert(find(out[..], "Meters") >= 0);
    loon::snapshot(f, loon::Rect { 0, 32, 98, 1 }, tel_out);
    assert(find(tel_out[..], "Tap:") < 0);

    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };

    // Press 'M' (collapse rail), 'e' (EQ overlay), '+' (vol), '.' (rate), 'v' (tap), ' ' (play/pause), 'q' (quit)
    m.rec_count = 0;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Me+.v q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.vis_layout.show_meter_rail);
    assert(m.show_spec_eq);
    assert(m.snap.volume > 0.54);
    assert(m.snap.playback_rate > 1.04);
    assert(m.snap.vis_tap_pre_eq);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetVolumeRel));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetRate));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetVisTapPreEq));
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.Toggle));

    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Meters") < 0);
    loon::snapshot(f, loon::Rect { 0, 32, 120, 1 }, tel_out);
    assert(find(tel_out[..], "Tap:Pre-EQ") >= 0);

    // Test keyboard layout actions: 'p' (preset cycle), '|' (split H), 'm' (cycle widget), 'f' (solo), 'x' (close)
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "p|mfq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.solo_zoom && !m.show_focus);

    // 'F' toggles Focus even from Visualizer while 'f' exits Focus without clearing solo_zoom
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Fq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.show_focus && m.vis_layout.solo_zoom);

    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "fq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_focus && m.vis_layout.solo_zoom);

    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "fq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_focus && !m.vis_layout.solo_zoom);

    // On Parametric EQ (eq_mode == 0), 'f' cycles band filter type while 'F' toggles Focus
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "1ifq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.screen == kometa_tui::TuiScreen.EqAnalysis && !m.show_focus);
    assert(m.snap.eq_band_count == 1 && m.snap.eq_bands[0].kind == 6);

    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Fq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.show_focus);

    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Fq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(!m.show_focus);
    m.screen = kometa_tui::TuiScreen.Visualizer;
}

fn test_mouse_scroll_zoom_and_kbd_resize_clamp() {
    var m = kometa_tui::TuiModel { .. };
    seed_vis_model(m);
    kometa_tui::tui_widgets_init();
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.DualCol);
    var f = loon::Frame { .. };
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);

    let left_leaf = m.vis_layout.nodes[m.vis_layout.root_idx].left;
    let right_leaf = m.vis_layout.nodes[m.vis_layout.root_idx].right;
    let lr = m.vis_layout.leaf_rects[left_leaf];
    let rr = m.vis_layout.leaf_rects[right_leaf];
    assert(lr.width >= 12 && rr.width >= 12);

    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 120, 34 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };

    // Scroll WheelUp over zoomable leaf (Oscilloscope) adjusts zoom_gain without changing volume
    let init_vol = m.snap.volume;
    m.rec_count = 0;
    let sx = rr.x + 2 + 1;
    let sy = rr.y + 2 + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<64;", sx, ";", sy, "Mq")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[right_leaf].zoom_gain == 1);
    assert(m.vis_layout.active_leaf == right_leaf);
    assert(abs(m.snap.volume - init_vol) < 0.001);
    assert(!has_cmd(m, kometa_ipc::DaemonCmdKind.SetVolumeRel));

    // Scroll WheelUp with Shift modifier (64 | 4 = 68) falls back to SetVolumeRel
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<68;", sx, ";", sy, "Mq")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[right_leaf].zoom_gain == 1);
    assert(m.snap.volume > init_vol + 0.01);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetVolumeRel));

    // Scroll WheelUp over non-zoomable widget (MetersTile) falls back to SetVolumeRel
    m.vis_layout.nodes[left_leaf].widget = kometa_tui::VisWidgetKind.MetersTile;
    let vol_before_m = m.snap.volume;
    m.rec_count = 0;
    let lx = lr.x + 2 + 1;
    let ly = lr.y + 2 + 1;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, str("\x1b[<64;", lx, ";", ly, "Mq")[..]));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[left_leaf].zoom_gain == 0);
    assert(m.snap.volume > vol_before_m + 0.01);
    assert(has_cmd(m, kometa_ipc::DaemonCmdKind.SetVolumeRel));

    // Keyboard resize '[' clamps against 12-col child minimum with zero dead-zone overshoot
    var st = kometa_tui::VisLayoutState { .. };
    kometa_tui::vis_layout_init(st);
    kometa_tui::vis_layout_apply_preset(st, kometa_tui::VisLayoutPreset.DualCol);
    kometa_tui::vis_layout_compute_rects(st, loon::Rect { 0, 0, 40, 20 });
    for _ in 12 { assert(kometa_tui::vis_layout_resize_active(st, -1, 0)); }
    let l0 = st.nodes[st.root_idx].left;
    let r0 = st.nodes[st.root_idx].right;
    assert(st.leaf_rects[l0].width == 12 && st.leaf_rects[r0].width == 28);
    assert(st.nodes[st.root_idx].ratio_q10 >= 300);
    assert(kometa_tui::vis_layout_resize_active(st, 1, 0));
    assert(st.leaf_rects[l0].width > 12);
}

fn main() {
    test_presets_and_tree_limits();
    test_mouse_drag_clamp_and_dblclick_reset();
    test_solo_focus_swap_and_json_roundtrip();
    test_tui_integration_rail_telemetry_and_hotkeys();
    test_mouse_scroll_zoom_and_kbd_resize_clamp();
    test_screen3_prefs_json_compat_and_clamp();
    print("tui vis layout tests ok\n");
}
