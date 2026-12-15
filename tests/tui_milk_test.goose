// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui milkdrop tests ok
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

fn seed_milk_vis(vis: kometa_ipc::DaemonVisPacket&) {
    vis = kometa_ipc::DaemonVisPacket {
        seq:         1,
        playing:     true,
        bass_energy: 200,
        mid_energy:  140,
        high_energy: 95,
        beat_pulse:  180,
        band_count:  64,
        scope_len:   64,
        pcm_len:     256,
        ..
    };
    for i in 256 {
        let th = (i as f64) * 0.14;
        let s_l = (kometa_dsp::dsp_sin(th) * 20000.0) as! i16;
        let s_r = (kometa_dsp::dsp_cos(th) * 18000.0) as! i16;
        vis.pcm_l_q[i] = s_l;
        vis.pcm_r_q[i] = s_r;
    }
    for i in 64 {
        vis.levels_q[i] = 160;
        vis.scope_q[i] = ((kometa_dsp::dsp_sin(i * 0.25) * 90.0) as! i8);
        vis.scope_r_q[i] = ((kometa_dsp::dsp_cos(i * 0.25) * 80.0) as! i8);
    }
}

fn count_non_black_pixels(s: const loon::Surface&) -> i64 {
    var cnt: i64 = 0;
    for i in s.pixels.len {
        let px = s.pixels[i];
        if px.red > 2 || px.green > 2 || px.blue > 2 {
            cnt += 1;
        }
    }
    return cnt;
}

fn approx_eq(a: f64, b: f64, eps: f64) -> bool {
    let d = a - b;
    return (if d < 0.0 { -d } else { d }) <= eps;
}

fn test_eel_vm_eval_and_errors() {
    var prog = kometa_tui::EelProgram { .. };
    let src = "zoom = zoom + 0.1 * sin(time); q1 = if(above(bass, 1.2), 1, 0);";
    assert(kometa_tui::eel_compile(src, prog));
    assert(prog.compiled);

    var vars: f64[64] = [0.0; 64];
    vars[kometa_tui::EEL_VAR_TIME] = kometa_dsp::DSP_HALF_PI;
    vars[kometa_tui::EEL_VAR_ZOOM] = 1.0;
    vars[kometa_tui::EEL_VAR_BASS] = 1.5;
    kometa_tui::eel_eval(prog, vars[..]);
    assert(approx_eq(vars[kometa_tui::EEL_VAR_ZOOM], 1.1, 1e-6));
    assert(approx_eq(vars[kometa_tui::EEL_VAR_Q1], 1.0, 1e-9));

    vars[kometa_tui::EEL_VAR_BASS] = 0.8;
    kometa_tui::eel_eval(prog, vars[..]);
    assert(approx_eq(vars[kometa_tui::EEL_VAR_Q1], 0.0, 1e-9));

    // Safe division by zero (1 / 0 -> 0.0) and non-finite guards
    var div_prog = kometa_tui::EelProgram { .. };
    assert(kometa_tui::eel_compile("q2 = 1 / 0; q3 = 5 % 0; q4 = sqrt(-4); q5 = log(0);", div_prog));
    kometa_tui::eel_eval(div_prog, vars[..]);
    assert(kometa_dsp::dsp_is_finite(vars[kometa_tui::EEL_VAR_Q2]));
    assert(vars[kometa_tui::EEL_VAR_Q2] == 0.0);
    assert(vars[kometa_tui::EEL_VAR_Q3] == 0.0);
    assert(vars[kometa_tui::EEL_VAR_Q4] == 0.0);
    assert(vars[kometa_tui::EEL_VAR_Q5] == 0.0);

    // Compound ops, trig/math functions, comparisons, and unary minus
    var fn_prog = kometa_tui::EelProgram { .. };
    let fn_src = "q6 = 2; q6 += 3; q6 *= 2; q7 = clamp(abs(-5), 0, 4); q8 = bnot(equal(1, 2)) + band(above(3, 2), below(1, 2));";
    assert(kometa_tui::eel_compile(fn_src, fn_prog));
    kometa_tui::eel_eval(fn_prog, vars[..]);
    assert(approx_eq(vars[kometa_tui::EEL_VAR_Q6], 10.0, 1e-9));
    assert(approx_eq(vars[kometa_tui::EEL_VAR_Q7], 4.0, 1e-9));
    assert(approx_eq(vars[kometa_tui::EEL_VAR_Q8], 2.0, 1e-9));

    // Malformed EEL2 syntax returns false without panicking
    var bad_prog = kometa_tui::EelProgram { .. };
    assert(!kometa_tui::eel_compile("zoom = + * ;", bad_prog));
    assert(!kometa_tui::eel_compile("zoom = (1 + 2;", bad_prog));
    assert(!kometa_tui::eel_compile("unknown_fn(1, 2);", bad_prog));
    assert(!kometa_tui::eel_compile("sin(1, 2);", bad_prog));
}

fn test_milk_preset_parser_and_hlsl_strip() {
    let raw = str(
        "MILKDROP_PRESET_VERSION=201\n",
        "[preset00]\n",
        "fDecay=0.950\n",
        "fZoom=1.020\n",
        "fRot=0.015\n",
        "fCx=0.5\n",
        "fCy=0.5\n",
        "fDx=0.002\n",
        "fDy=-0.003\n",
        "fWarp=1.25\n",
        "fSX=1.05\n",
        "fSY=0.95\n",
        "nWaveMode=4\n",
        "fWaveScale=1.5\n",
        "fWaveR=0.2\n",
        "fWaveG=0.8\n",
        "fWaveB=1.0\n",
        "fWaveA=0.9\n",
        "fOuterBorderSize=0.05\n",
        "fOuterBorderR=0.9\n",
        "fOuterBorderG=0.1\n",
        "fOuterBorderB=0.2\n",
        "fOuterBorderA=0.8\n",
        "fInnerBorderSize=0.02\n",
        "fInnerBorderR=0.1\n",
        "fInnerBorderG=0.9\n",
        "fInnerBorderB=0.3\n",
        "fInnerBorderA=0.6\n",
        "wavecode_0_enabled=1\n",
        "wavecode_0_samples=64\n",
        "wavecode_0_r=0.9\n",
        "wavecode_0_g=0.5\n",
        "wavecode_0_b=0.1\n",
        "wavecode_0_a=1.0\n",
        "wave_0_per_point1=x = sample; y = 0.5 + 0.25 * value1;\n",
        "shapecode_0_enabled=1\n",
        "shapecode_0_sides=6\n",
        "shapecode_0_rad=0.15\n",
        "shapecode_0_r=1.0\n",
        "shapecode_0_a=0.7\n",
        "shape_0_per_frame1=ang = ang + 0.1 * time;\n",
        "per_frame_1=zoom = zoom + 0.02 * bass;\n",
        "per_frame_2=q1 = sin(time);\n",
        "per_pixel_1=rot = rot + 0.01 * rad;\n",
        "warp_1=`shader_body { ret = tex2D(sampler_main, uv).xyz; }\n",
        "comp_1=`shader_body { ret = tex2D(sampler_main, uv).xyz * 1.2; }\n",
    );

    var p = kometa_tui::MilkPreset { .. };
    assert(kometa_tui::milk_parse_preset(raw[..], p));
    assert(p.has_hlsl);
    assert(approx_eq(p.decay, 0.95, 1e-6));
    assert(approx_eq(p.zoom, 1.02, 1e-6));
    assert(approx_eq(p.rot, 0.015, 1e-6));
    assert(approx_eq(p.dx, 0.002, 1e-6));
    assert(approx_eq(p.dy, -0.003, 1e-6));
    assert(approx_eq(p.warp, 1.25, 1e-6));
    assert(p.wave_mode == 4);
    assert(approx_eq(p.ob_size, 0.05, 1e-6));
    assert(approx_eq(p.ib_size, 0.02, 1e-6));
    assert(p.per_frame.compiled);
    assert(p.per_pixel.compiled);
    assert(p.waves[0].enabled);
    assert(p.waves[0].samples == 64);
    assert(p.waves[0].per_point.compiled);
    assert(p.shapes[0].enabled);
    assert(p.shapes[0].sides == 6);
    assert(p.shapes[0].per_frame.compiled);

    var bad = kometa_tui::MilkPreset { .. };
    assert(!kometa_tui::milk_parse_preset("not a milk preset\x00\x01", bad));
}

fn test_milk_render_decay_resize_and_ui_cycling() {
    let raw = str(
        "[preset00]\n",
        "fDecay=0.85\n",
        "fZoom=1.05\n",
        "fRot=0.04\n",
        "nWaveMode=4\n",
        "fWaveScale=1.2\n",
        "fWaveR=0.2\n",
        "fWaveG=0.9\n",
        "fWaveB=1.0\n",
        "fWaveA=1.0\n",
        "fOuterBorderSize=0.03\n",
        "fOuterBorderR=0.5\n",
        "fOuterBorderG=0.2\n",
        "fOuterBorderB=0.8\n",
        "fOuterBorderA=0.8\n",
        "per_frame_1=zoom = zoom + 0.02 * bass;\n",
        "per_pixel_1=rot = rot + 0.02 * rad;\n",
    );
    var preset = kometa_tui::MilkPreset { .. };
    assert(kometa_tui::milk_parse_preset(raw[..], preset));
    assert(!preset.has_hlsl);

    var state = kometa_tui::MilkSlotState { .. };
    var vis = kometa_ipc::DaemonVisPacket { .. };
    seed_milk_vis(vis);
    var surf = loon::Surface { .. };
    assert(loon::surface_begin(surf, 64, 32));

    kometa_tui::milk_render_frame(state, preset, vis, 16.6, surf);
    let nz1 = count_non_black_pixels(surf);
    assert(nz1 > 0);

    // Silence wave on frame 2: decaying feedback from frame 1 must still leave lit pixels
    var quiet = kometa_ipc::DaemonVisPacket { .. };
    quiet.seq = 2;
    quiet.playing = true;
    preset.wave_a = 0.0;
    preset.ob_a = 0.0;
    kometa_tui::milk_render_frame(state, preset, quiet, 16.6, surf);
    let nz2 = count_non_black_pixels(surf);
    assert(nz2 > 0);

    // Resize cleans buffers without OOM/panic and continues rendering
    assert(loon::surface_begin(surf, 96, 48));
    kometa_tui::milk_render_frame(state, preset, vis, 16.6, surf);
    assert(surf.width == 96 && surf.height == 48);
    assert(surf.pixels.len == 96 * 48);

    // UI empty-dir hint, [1.x] tag, and '(' / ')' / PageUp / PageDown cycling
    var m = kometa_tui::TuiModel { .. };
    kometa_tui::model_init(m);
    m.offline_mode = true;
    m.screen = kometa_tui::TuiScreen.Visualizer;
    seed_milk_vis(m.vis);
    kometa_tui::tui_widgets_init();
    kometa_tui::g_milk_reg = kometa_tui::MilkPresetRegistry { .. };
    kometa_tui::milk_pool_free_all(kometa_tui::g_milk_pool);
    defer kometa_tui::milk_pool_free_all(kometa_tui::g_milk_pool);

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.Solo1x1);
    let al = m.vis_layout.active_leaf as i64;
    m.vis_layout.nodes[al].widget = kometa_tui::VisWidgetKind.MilkDropSlot;
    assert(loon::begin(f, 70, 20));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "No .milk presets") >= 0);

    // Create temp dir with 1.x preset and HLSL preset
    let base = str(".lit/cache/milk_test_", kometa_ipc::proc_pid());
    let mdir = str(base[..], "/milk");
    let _ = make_dir(".lit");
    let _ = make_dir(".lit/cache");
    let _ = make_dir(base[..]);
    let _ = make_dir(mdir[..]);
    assert(write_file(str(mdir[..], "/a_classic.milk"), raw[..]));
    let hlsl_raw = str(
        "[preset00]\n",
        "fDecay=0.96\n",
        "per_frame_1=zoom = 1.03;\n",
        "warp_1=`shader_body { ret = 0; }\n",
    );
    assert(write_file(str(mdir[..], "/b_hlsl2.milk"), hlsl_raw[..]));
    assert(kometa_tui::milk_scan_dir(kometa_tui::g_milk_reg, mdir[..]) == 2);

    m.vis_layout.nodes[al].milk_idx = 0;
    assert(loon::begin(f, 70, 20));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "a_classic") >= 0);
    assert(find(out[..], "[1.x]") < 0);

    // Select HLSL preset (index 1) -> title shows [1.x] tag
    m.vis_layout.nodes[al].milk_idx = 1;
    assert(loon::begin(f, 70, 20));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "b_hlsl2") >= 0);
    assert(find(out[..], "[1.x]") >= 0);

    // Cycle milk_idx with '(', ')', PageUp, PageDown
    m.vis_layout.nodes[al].milk_idx = 0;
    let opts = loon::TerminalOptions {
        size:  loon::TerminalSize { 100, 28 },
        input: loon::InputModes { mouse: loon::MouseMode.Drag, paste: true, .. },
        ..
    };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, ")q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[al].milk_idx == 1);
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "(q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[al].milk_idx == 0);
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[6~q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[al].milk_idx == 1);
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\x1b[5~q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[al].milk_idx == 0);
}

fn test_milk_extra_eel_modes_picker_and_cap() {
    var sym = kometa_tui::EelSymTab { .. };
    kometa_tui::eel_sym_init(sym);
    var prog = kometa_tui::EelProgram { .. };
    let src = str(
        "// trig/math & dynamic vars\n",
        "q16 = atan2(1, 0) + tan(0); /* mid */ q32 = floor(-1.2) + ceil(1.2) + int(-2.9);\n",
        "t1 = sqr(3) - 2^3^2; reg00 = min(exp(0), max(log(1), pow(2, 3)));\n",
        "q1 = (asin(1) > 1.5) + (acos(0) >= 1.5) + (atan(1) < 0.8) + (1 != 2) + (2 == 2);\n",
        "q2 = rand(10); my_var = 5; my_var -= 2; my_var /= 2; q3 = my_var;\n",
    );
    assert(kometa_tui::eel_compile_sym(src[..], prog, sym));
    var vars: f64[64] = [0.0; 64];
    vars[kometa_tui::EEL_VAR_FRAME] = 3;
    kometa_tui::eel_eval(prog, vars[..]);
    assert(approx_eq(vars[kometa_tui::eel_sym_find(sym, "q16")], kometa_dsp::DSP_HALF_PI, 1e-6));
    assert(approx_eq(vars[kometa_tui::eel_sym_find(sym, "q32")], -2.0, 1e-9));
    assert(approx_eq(vars[kometa_tui::eel_sym_find(sym, "t1")], 9.0 - 512.0, 1e-6));
    assert(approx_eq(vars[kometa_tui::eel_sym_find(sym, "reg00")], 1.0, 1e-6));
    assert(approx_eq(vars[kometa_tui::EEL_VAR_Q1], 5.0, 1e-9));
    assert(vars[kometa_tui::EEL_VAR_Q2] >= 0.0 && vars[kometa_tui::EEL_VAR_Q2] < 10.0);
    assert(approx_eq(vars[kometa_tui::EEL_VAR_Q3], 1.5, 1e-9));

    // All 8 wave modes + custom wave & shape render cleanly
    var preset = kometa_tui::MilkPreset { .. };
    assert(kometa_tui::milk_parse_preset("[preset00]\nwavecode_0_enabled=1\nshapecode_0_enabled=1\n", preset));
    var state = kometa_tui::MilkSlotState { .. };
    var vis = kometa_ipc::DaemonVisPacket { .. };
    seed_milk_vis(vis);
    var surf = loon::Surface { .. };
    assert(loon::surface_begin(surf, 64, 32));
    for wm in 8 {
        preset.wave_mode = wm as! i32;
        kometa_tui::milk_render_frame(state, preset, vis, 16.6, surf);
        assert(count_non_black_pixels(surf) > 0);
    }

    // Picker modal lists MilkDrop presets and applies selected preset; 4-slot cap holds
    var m = kometa_tui::TuiModel { .. };
    kometa_tui::model_init(m);
    m.offline_mode = true;
    m.screen = kometa_tui::TuiScreen.Visualizer;
    seed_milk_vis(m.vis);
    kometa_tui::tui_widgets_init();
    kometa_tui::milk_pool_free_all(kometa_tui::g_milk_pool);
    defer kometa_tui::milk_pool_free_all(kometa_tui::g_milk_pool);
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.Solo1x1);

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    let opts = loon::TerminalOptions { size: loon::TerminalSize { 100, 28 }, .. };
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "wq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.show_vis_picker);
    m.vis_picker_sel = kometa_tui::tui_vis_picker_count(0) - 1;
    assert(loon::begin(f, 100, 28));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Milk: a_classic") >= 0);
    assert(find(out[..], "Milk [1.x]: b_hlsl2") >= 0);

    // Press Enter on Milk [1.x]: b_hlsl2 -> switches leaf to MilkDropSlot #1
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "\rq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    let al = m.vis_layout.active_leaf as i64;
    assert(m.vis_layout.nodes[al].widget == kometa_tui::VisWidgetKind.MilkDropSlot);
    assert(m.vis_layout.nodes[al].milk_idx == 1);

    // 5 concurrent MilkDrop panes cap at 4 without domino eviction
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.Grid3x2);
    var leaves: i8[9] = [-1; 9];
    assert(kometa_tui::vis_layout_collect_leaves(m.vis_layout, leaves) == 6);
    for i in 1..5 {
        m.vis_layout.nodes[leaves[i]].widget = kometa_tui::VisWidgetKind.MilkDropSlot;
        m.vis_layout.nodes[leaves[i]].milk_idx = 0;
    }
    kometa_tui::milk_pool_free_all(kometa_tui::g_milk_pool);
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    assert(kometa_tui::g_milk_pool.load_count == 4);
    m.vis_layout.nodes[leaves[0]].widget = kometa_tui::VisWidgetKind.MilkDropSlot;
    m.vis_layout.nodes[leaves[0]].milk_idx = 0;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(kometa_tui::g_milk_pool.load_count == 4);
    assert(find(out[..], "Max 4 active MilkDrop") >= 0);
}

fn test_milk_extreme_values_and_deep_unary() {
    var prog = kometa_tui::EelProgram { .. };
    let ext_src = str(
        "dx = 1e12; q1 = sin(1e25) + cos(1e25) + tan(1e25);\n",
        "q2 = 1e20 % 3; q3 = pow(2.0, 1e20) + pow(-2.0, 1e20);\n",
        "q4 = rand(10); rot = 1e25; zoom = 1e-12; q5 = 1e20;\n",
    );
    assert(kometa_tui::eel_compile(ext_src[..], prog));
    var vars: f64[64] = [0.0; 64];
    vars[kometa_tui::EEL_VAR_FRAME] = -42.0;
    vars[kometa_tui::EEL_VAR_TIME] = -1e20;
    kometa_tui::eel_eval(prog, vars[..]);
    for i in 5 {
        assert(kometa_dsp::dsp_is_finite(vars[kometa_tui::EEL_VAR_Q1 + i]));
    }
    assert(approx_eq(vars[kometa_tui::EEL_VAR_Q1], 1.0, 1e-6));
    assert(vars[kometa_tui::EEL_VAR_Q2] == 0.0);
    assert(vars[kometa_tui::EEL_VAR_Q4] >= 0.0 && vars[kometa_tui::EEL_VAR_Q4] < 10.0);

    // Extreme EEL2 warp, wave, and shape values render cleanly without UB/NaN/crash
    let ext_milk = str(
        "[preset00]\n",
        "wavecode_0_enabled=1\n",
        "shapecode_0_enabled=1\n",
        "per_frame_1=dx = 1e12; dy = -1e12; rot = 1e25; zoom = 1e-12; wave_mode = 1e20; wave_x = 1e20;\n",
        "per_pixel_1=dx = 1e20; rot = 1e25;\n",
        "wave_0_per_point1=x = 1e20; y = -1e20;\n",
        "shape_0_per_frame1=sides = 1e20; ang = 1e25; x = 1e20; y = -1e20;\n",
    );
    var p = kometa_tui::MilkPreset { .. };
    assert(kometa_tui::milk_parse_preset(ext_milk[..], p));
    var st = kometa_tui::MilkSlotState { .. };
    var vis = kometa_ipc::DaemonVisPacket { .. };
    seed_milk_vis(vis);
    var surf = loon::Surface { .. };
    assert(loon::surface_begin(surf, 32, 16));
    kometa_tui::milk_render_frame(st, p, vis, 16.6, surf);
    kometa_tui::milk_render_frame(st, p, vis, 16.6, surf);
    assert(surf.pixels.len == 32 * 16);

    // Deep unary chains (300 consecutive '-', '+', '!') fail cleanly without stack overflow
    var bad = kometa_tui::EelProgram { .. };
    var neg_chain: u8[>..] = [];
    var pos_chain: u8[>..] = [];
    var not_chain: u8[>..] = [];
    neg_chain.append("q1 = ");
    pos_chain.append("q1 = ");
    not_chain.append("q1 = ");
    for _ in 300 {
        neg_chain.push('-');
        pos_chain.push('+');
        not_chain.push('!');
    }
    neg_chain.append("1;");
    pos_chain.append("1;");
    not_chain.append("1;");
    assert(!kometa_tui::eel_compile(neg_chain[..], bad));
    assert(!kometa_tui::eel_compile(pos_chain[..], bad));
    assert(!kometa_tui::eel_compile(not_chain[..], bad));
}

fn test_milk_projectm_bridge_probe_and_fallback() {
    assert(!kometa_tui::pm_bridge_probe("/nonexistent/kometa_no_projectm"));
    assert(kometa_tui::g_pm_bridge.probed);
    assert(!kometa_tui::g_pm_bridge.available);
    assert(kometa_tui::g_pm_bridge.handle == 0);

    var vis = kometa_ipc::DaemonVisPacket { .. };
    seed_milk_vis(vis);
    var surf = loon::Surface { .. };
    assert(loon::surface_begin(surf, 64, 32));
    assert(!kometa_tui::pm_bridge_try_render(kometa_tui::g_pm_bridge, 0, "b_hlsl2.milk", vis, surf));
    assert(!kometa_tui::pm_bridge_try_render(kometa_tui::g_pm_bridge, -1, "b_hlsl2.milk", vis, surf));

    // Safe PCM interleaving: pcm_len == 0, normal count, and pcm_len > 512 clamped
    var lr_buf: i16[1024] = [0; 1024];
    var zero_vis = kometa_ipc::DaemonVisPacket { .. };
    zero_vis.pcm_len = 0;
    assert(kometa_tui::pm_bridge_interleave_pcm(zero_vis, lr_buf[..]) == 0);
    assert(!kometa_tui::pm_bridge_feed_pcm(0, zero_vis));

    vis.pcm_len = 4;
    vis.pcm_l_q[0] = 111;
    vis.pcm_r_q[0] = -222;
    vis.pcm_l_q[3] = 333;
    vis.pcm_r_q[3] = -444;
    assert(kometa_tui::pm_bridge_interleave_pcm(vis, lr_buf[..]) == 4);
    assert(lr_buf[0] == 111 && lr_buf[1] == -222 && lr_buf[6] == 333 && lr_buf[7] == -444);

    vis.pcm_len = 9999;
    assert(kometa_tui::pm_bridge_interleave_pcm(vis, lr_buf[..]) == 512);
    assert(!kometa_tui::pm_bridge_feed_pcm(0, vis));

    kometa_tui::pm_bridge_shutdown(kometa_tui::g_pm_bridge);
    assert(kometa_tui::g_pm_bridge.handle == 0);
    assert(!kometa_tui::g_pm_bridge.available);

    let _ = kometa_tui::pm_bridge_init("/nonexistent/kometa_no_projectm", "/nonexistent/kometa-tui.exe");
    kometa_tui::pm_bridge_shutdown(kometa_tui::g_pm_bridge);
    assert(!kometa_tui::g_pm_bridge.probed);
    assert(!kometa_tui::g_pm_bridge.available);
    assert(kometa_tui::g_pm_bridge.handle == 0);

    // Transparent CPU 1.x fallback on HLSL preset when projectM bridge is unavailable
    var m = kometa_tui::TuiModel { .. };
    kometa_tui::model_init(m);
    m.offline_mode = true;
    m.screen = kometa_tui::TuiScreen.Visualizer;
    seed_milk_vis(m.vis);
    kometa_tui::tui_widgets_init();
    kometa_tui::g_milk_reg = kometa_tui::MilkPresetRegistry { .. };
    kometa_tui::milk_pool_free_all(kometa_tui::g_milk_pool);
    defer kometa_tui::milk_pool_free_all(kometa_tui::g_milk_pool);

    let base = str(".lit/cache/milk_pm_fb_", kometa_ipc::proc_pid());
    let mdir = str(base[..], "/milk");
    let _ = make_dir(".lit");
    let _ = make_dir(".lit/cache");
    let _ = make_dir(base[..]);
    let _ = make_dir(mdir[..]);
    let hlsl_raw = str(
        "[preset00]\n",
        "fDecay=0.96\n",
        "nWaveMode=4\n",
        "fWaveA=1.0\n",
        "per_frame_1=zoom = 1.03;\n",
        "warp_1=`shader_body { ret = 0; }\n",
    );
    assert(write_file(str(mdir[..], "/hlsl_fb.milk"), hlsl_raw[..]));
    assert(kometa_tui::milk_scan_dir(kometa_tui::g_milk_reg, mdir[..]) == 1);

    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.Solo1x1);
    let al = m.vis_layout.active_leaf as i64;
    m.vis_layout.nodes[al].widget = kometa_tui::VisWidgetKind.MilkDropSlot;
    m.vis_layout.nodes[al].milk_idx = 0;
    assert(loon::begin(f, 70, 20));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "[1.x]") >= 0);
    assert(count_non_black_pixels(kometa_tui::g_vis_surface) > 0);
}

fn main() {
    test_eel_vm_eval_and_errors();
    test_milk_preset_parser_and_hlsl_strip();
    test_milk_render_decay_resize_and_ui_cycling();
    test_milk_extra_eel_modes_picker_and_cap();
    test_milk_extreme_values_and_deep_unary();
    test_milk_projectm_bridge_probe_and_fallback();
    print("tui milkdrop tests ok\n");
}
