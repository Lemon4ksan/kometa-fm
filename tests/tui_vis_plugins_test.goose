// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui vis plugins tests ok
import std;
import os;
import binary;
import loon from "nicodes/loon@v0.7.1";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";
import kometa_tui from "../tui";

fn append_wasm_sec(dst: u8[>..]&, sec_id: u8, payload: const u8[:]) {
    dst.push(sec_id);
    gosling::encode_u32_leb(payload.len as! u32, dst);
    dst.append(payload);
}

fn append_f32_const(dst: u8[>..]&, v: f32) {
    dst.push(0x43);
    let bits = binary::bits_of_f32(v);
    dst.push((bits & 0xFF) as u8);
    dst.push(((bits >> 8) & 0xFF) as u8);
    dst.push(((bits >> 16) & 0xFF) as u8);
    dst.push(((bits >> 24) & 0xFF) as u8);
}

// Builds a minimal kometa_vis_v1 plugin:
// - imports env.sinf(f32) -> f32 (tests HostRouter + step dispatch)
// - exports memory, kometa_vis_api_version (returns api_ver), kometa_vis_alloc_input (2048),
//   kometa_vis_init, kometa_vis_resize (reuses buffer when w*h*4 <= cap),
//   kometa_vis_render (gradient + levels_l[0] + sinf; or infinite loop if spin_loop=true),
//   kometa_vis_name ("SineTest" or "SpinLoop")
fn build_test_vis_wasm(out: u8[>..]&, api_ver: u8, spin_loop: bool) {
    out.clear();
    let hdr: u8[8] = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00];
    out.append(hdr[..]);

    // Type section:
    // 0: (f32) -> f32
    // 1: () -> i32
    // 2: (i32, i32) -> i32
    // 3: (i32, i32, i32, i32, f32) -> i32
    let types: u8[26] = [
        4,
        0x60, 1, 0x7D, 1, 0x7D,
        0x60, 0, 1, 0x7F,
        0x60, 2, 0x7F, 0x7F, 1, 0x7F,
        0x60, 5, 0x7F, 0x7F, 0x7F, 0x7F, 0x7D, 1, 0x7F,
        0,
    ];
    append_wasm_sec(out, 1, types[0..25]);

    // Import section: env.sinf (func type 0 -> func index 0)
    var imp: u8[>..] = [];
    imp.push(1);
    imp.push(3); imp.append("env");
    imp.push(4); imp.append("sinf");
    imp.push(0x00); imp.push(0);
    append_wasm_sec(out, 2, imp[..]);

    // Functions 1..6
    let funcs: u8[7] = [6, 1, 1, 2, 2, 3, 2];
    append_wasm_sec(out, 3, funcs[..]);

    // Memory section: 1 memory, min=1 page
    let mem: u8[3] = [1, 0x00, 1];
    append_wasm_sec(out, 5, mem[..]);

    // Globals: 0=heap_ptr (4096), 1=fb_ptr (0), 2=fb_cap (0)
    let globals: u8[18] = [
        3,
        0x7F, 0x01, 0x41, 0x80, 0x20, 0x0B,
        0x7F, 0x01, 0x41, 0x00, 0x0B,
        0x7F, 0x01, 0x41, 0x00, 0x0B,
        0,
    ];
    append_wasm_sec(out, 6, globals[0..17]);
    // Export section
    var exp: u8[>..] = [];
    exp.push(7);
    exp.push(6); exp.append("memory"); exp.push(0x02); exp.push(0);
    exp.push(22); exp.append("kometa_vis_api_version"); exp.push(0x00); exp.push(1);
    exp.push(22); exp.append("kometa_vis_alloc_input"); exp.push(0x00); exp.push(2);
    exp.push(15); exp.append("kometa_vis_init"); exp.push(0x00); exp.push(3);
    exp.push(17); exp.append("kometa_vis_resize"); exp.push(0x00); exp.push(4);
    exp.push(17); exp.append("kometa_vis_render"); exp.push(0x00); exp.push(5);
    exp.push(15); exp.append("kometa_vis_name"); exp.push(0x00); exp.push(6);
    append_wasm_sec(out, 7, exp[..]);

    var code: u8[>..] = [];
    code.push(6);

    // f1: kometa_vis_api_version() -> api_ver
    let b1: u8[4] = [0, 0x41, api_ver, 0x0B];
    gosling::encode_u32_leb(b1.len as! u32, code);
    code.append(b1[..]);

    // f2: kometa_vis_alloc_input() -> 2048
    let b2: u8[5] = [0, 0x41, 0x80, 0x10, 0x0B];
    gosling::encode_u32_leb(b2.len as! u32, code);
    code.append(b2[..]);

    // f3: kometa_vis_init(max_w, max_h) -> call resize(max_w, max_h)
    let b3: u8[8] = [0, 0x20, 0, 0x20, 1, 0x10, 4, 0x0B];
    gosling::encode_u32_leb(b3.len as! u32, code);
    code.append(b3[..]);

    // f4: kometa_vis_resize(w, h) -> ptr (reuses fb_ptr if w*h*4 <= fb_cap)
    var b4: u8[>..] = [];
    b4.push(1); b4.push(3); b4.push(0x7F); // locals 2=need, 3=ptr, 4=end
    b4.push(0x20); b4.push(0); b4.push(0x41); b4.push(1); b4.push(0x48);
    b4.push(0x04); b4.push(0x40); b4.push(0x41); b4.push(0); b4.push(0x0F); b4.push(0x0B);
    b4.push(0x20); b4.push(1); b4.push(0x41); b4.push(1); b4.push(0x48);
    b4.push(0x04); b4.push(0x40); b4.push(0x41); b4.push(0); b4.push(0x0F); b4.push(0x0B);
    b4.push(0x20); b4.push(0); b4.push(0x20); b4.push(1); b4.push(0x6C);
    b4.push(0x41); b4.push(4); b4.push(0x6C); b4.push(0x21); b4.push(2);
    b4.push(0x23); b4.push(1); b4.push(0x41); b4.push(0); b4.push(0x47);
    b4.push(0x04); b4.push(0x40);
    b4.push(0x20); b4.push(2); b4.push(0x23); b4.push(2); b4.push(0x4C);
    b4.push(0x04); b4.push(0x40); b4.push(0x23); b4.push(1); b4.push(0x0F); b4.push(0x0B);
    b4.push(0x0B);
    b4.push(0x23); b4.push(0); b4.push(0x21); b4.push(3);
    b4.push(0x20); b4.push(3); b4.push(0x20); b4.push(2); b4.push(0x6A); b4.push(0x21); b4.push(4);
    b4.push(0x02); b4.push(0x40);
    b4.push(0x03); b4.push(0x40);
    b4.push(0x20); b4.push(4); b4.push(0x3F); b4.push(0x00); b4.push(0x41); b4.push(16); b4.push(0x74);
    b4.push(0x4C); b4.push(0x0D); b4.push(1);
    b4.push(0x41); b4.push(1); b4.push(0x40); b4.push(0x00); b4.push(0x41); b4.push(0); b4.push(0x48);
    b4.push(0x04); b4.push(0x40); b4.push(0x41); b4.push(0); b4.push(0x0F); b4.push(0x0B);
    b4.push(0x0C); b4.push(0);
    b4.push(0x0B); b4.push(0x0B);
    b4.push(0x20); b4.push(4); b4.push(0x24); b4.push(0);
    b4.push(0x20); b4.push(3); b4.push(0x24); b4.push(1);
    b4.push(0x20); b4.push(2); b4.push(0x24); b4.push(2);
    b4.push(0x20); b4.push(3); b4.push(0x0B);
    gosling::encode_u32_leb(b4.len as! u32, code);
    code.append(b4[..]);
    // f5: kometa_vis_render(input_ptr, fb_ptr, w, h, dt_ms) -> i32
    var b5: u8[>..] = [];
    if spin_loop {
        b5.push(0);
        b5.push(0x03); b5.push(0x40); b5.push(0x0C); b5.push(0x00); b5.push(0x0B);
        b5.push(0x41); b5.push(0x00); b5.push(0x0B);
    } else {
        b5.push(1); b5.push(7); b5.push(0x7F);
        b5.push(0x20); b5.push(0); b5.push(0x2A); b5.push(0x02); b5.push(32);
        append_f32_const(b5, 255.0);
        b5.push(0x94); b5.push(0xA8); b5.push(0x21); b5.push(5);
        b5.push(0x20); b5.push(4);
        append_f32_const(b5, 0.05);
        b5.push(0x94);
        append_f32_const(b5, 1.0);
        b5.push(0x92); b5.push(0x10); b5.push(0); b5.push(0x91);
        append_f32_const(b5, 200.0);
        b5.push(0x94); b5.push(0xA8); b5.push(0x21); b5.push(6);
        b5.push(0x41); b5.push(0); b5.push(0x21); b5.push(7);
        b5.push(0x02); b5.push(0x40); b5.push(0x03); b5.push(0x40);
        b5.push(0x20); b5.push(7); b5.push(0x20); b5.push(3); b5.push(0x4E); b5.push(0x0D); b5.push(1);
        b5.push(0x41); b5.push(0); b5.push(0x21); b5.push(8);
        b5.push(0x02); b5.push(0x40); b5.push(0x03); b5.push(0x40);
        b5.push(0x20); b5.push(8); b5.push(0x20); b5.push(2); b5.push(0x4E); b5.push(0x0D); b5.push(1);
        b5.push(0x20); b5.push(1);
        b5.push(0x20); b5.push(7); b5.push(0x20); b5.push(2); b5.push(0x6C);
        b5.push(0x20); b5.push(8); b5.push(0x6A);
        b5.push(0x41); b5.push(2); b5.push(0x74); b5.push(0x6A); b5.push(0x21); b5.push(9);
        b5.push(0x20); b5.push(8); b5.push(0x41); b5.push(2); b5.push(0x74);
        b5.push(0x41); b5.push(0xFF); b5.push(0x01); b5.push(0x71); b5.push(0x21); b5.push(10);
        b5.push(0x41); b5.push(0xFF); b5.push(0x01); b5.push(0x41); b5.push(24); b5.push(0x74);
        b5.push(0x20); b5.push(10); b5.push(0x41); b5.push(16); b5.push(0x74); b5.push(0x72);
        b5.push(0x20); b5.push(6); b5.push(0x41); b5.push(0xFF); b5.push(0x01); b5.push(0x71);
        b5.push(0x41); b5.push(8); b5.push(0x74); b5.push(0x72);
        b5.push(0x20); b5.push(5); b5.push(0x41); b5.push(0xFF); b5.push(0x01); b5.push(0x71); b5.push(0x72);
        b5.push(0x21); b5.push(11);
        b5.push(0x20); b5.push(9); b5.push(0x20); b5.push(11); b5.push(0x36); b5.push(0x02); b5.push(0x00);
        b5.push(0x20); b5.push(8); b5.push(0x41); b5.push(1); b5.push(0x6A); b5.push(0x21); b5.push(8);
        b5.push(0x0C); b5.push(0); b5.push(0x0B); b5.push(0x0B);
        b5.push(0x20); b5.push(7); b5.push(0x41); b5.push(1); b5.push(0x6A); b5.push(0x21); b5.push(7);
        b5.push(0x0C); b5.push(0); b5.push(0x0B); b5.push(0x0B);
        b5.push(0x41); b5.push(0); b5.push(0x0B);
    }
    gosling::encode_u32_leb(b5.len as! u32, code);
    code.append(b5[..]);

    // f6: kometa_vis_name(dst_ptr, cap) -> i32 ("SineTest" / "SpinLoop")
    var b6: u8[>..] = [];
    b6.push(0);
    b6.push(0x20); b6.push(1); b6.push(0x41); b6.push(8); b6.push(0x48);
    b6.push(0x04); b6.push(0x40); b6.push(0x41); b6.push(0); b6.push(0x0F); b6.push(0x0B);
    let nm = if spin_loop { "SpinLoop" } else { "SineTest" };
    for i in 8 {
        b6.push(0x20); b6.push(0);
        b6.push(0x41);
        if nm[i] >= 64 { b6.push(nm[i] | 0x80); b6.push(0x00); } else { b6.push(nm[i]); }
        b6.push(0x3A); b6.push(0x00); b6.push(i as u8);
    }
    b6.push(0x41); b6.push(8); b6.push(0x0B);
    gosling::encode_u32_leb(b6.len as! u32, code);
    code.append(b6[..]);

    append_wasm_sec(out, 10, code[..]);
}
fn seed_plugin_test_model(m: kometa_tui::TuiModel&) {
    kometa_tui::model_init(m);
    m.offline_mode = true;
    m.screen = kometa_tui::TuiScreen.Visualizer;
    var snap = kometa_ipc::DaemonStateSnapshot {
        state_ver:     1,
        playing:       true,
        volume:        0.8,
        playback_rate: 1.0,
        sample_rate:   48000,
        channels:      2,
        ..
    };
    kometa_tui::model_sync_snapshot(m, snap);
    var vis = kometa_ipc::DaemonVisPacket {
        seq:         1,
        playing:     true,
        l_rms_db:    -12.5,
        r_rms_db:    -13.0,
        lufs_s_db:   -14.0,
        correlation: 0.85,
        balance:     0.1,
        band_count:  64,
        scope_len:   64,
        bass_energy: 204,
        mid_energy:  128,
        high_energy: 64,
        beat_pulse:  255,
        ..
    };
    vis.levels_l_q[0] = 204;
    vis.levels_r_q[0] = 102;
    vis.peaks_q[0] = 230;
    vis.scope_q[0] = 64;
    vis.scope_r_q[0] = -64;
    kometa_tui::model_sync_vis(m, vis);
}

fn test_pack_input_1408_layout() {
    kometa_tui::tui_theme_ensure_init();
    var m = kometa_tui::TuiModel { .. };
    seed_plugin_test_model(m);
    let pal = kometa_tui::tui_theme_get(0).palette;
    let chrome = kometa_tui::tui_theme_get(0).chrome;
    var buf: u8[1408] = [0; 1408];
    kometa_tui::vis_plugin_pack_input(m.vis, true, 2.5, 16.0, chrome, pal, buf[..]);
    assert(buf.len == 1408);
    var rd = binary::reader(buf[..]);
    let magic, ok0 = binary::read_u32le(rd);
    let ver, ok1 = binary::read_u32le(rd);
    assert(ok0 && ok1 && magic == 0x31564D4B && ver == 1);
    rd.pos = 16;
    let playing_u, ok_pl = binary::read_u32le(rd);
    assert(ok_pl && playing_u == 1);
    rd.pos = 32;
    let l0, ok_l0 = binary::read_f32le(rd);
    assert(ok_l0 && abs(l0 - (204.0 / 255.0)) < 0.01);
    rd.pos = 288;
    let r0, ok_r0 = binary::read_f32le(rd);
    assert(ok_r0 && abs(r0 - (102.0 / 255.0)) < 0.01);
    rd.pos = 1312;
    let lrms, ok_lr = binary::read_f32le(rd);
    assert(ok_lr && abs(lrms - (-12.5)) < 0.01);
    rd.pos = 1344;
    let beat, ok_bt = binary::read_f32le(rd);
    assert(ok_bt && abs(beat - 1.0) < 0.01);
    rd.pos = 1372;
    let bg, ok_bg = binary::read_u32le(rd);
    let pal0, ok_p0 = binary::read_u32le(rd);
    assert(ok_bg && ok_p0);
    // Packed [R, G, B, A] = little-endian 0xAABBGGRR (Kometa Default bg_deck = 0x0E111A, alpha = 0xFF)
    assert(bg == 0xFF1A110E);
    assert((bg & 0xFF) == chrome.bg_deck >> 16);
    assert(((bg >> 24) & 0xFF) == 0xFF);
    // palette_rgba[0] matches Kometa Default stop 0 (0x22D3EE -> 0xFFEED322)
    assert(pal0 == 0xFFEED322);
}

fn test_scan_render_resize_and_fault_isolation() {
    kometa_tui::tui_theme_ensure_init();
    var m = kometa_tui::TuiModel { .. };
    seed_plugin_test_model(m);
    let pal = kometa_tui::tui_theme_get(0).palette;
    let chrome = kometa_tui::tui_theme_get(0).chrome;

    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    let base = str(".lit/cache/vis_plugins_test_", kometa_ipc::proc_pid());
    let pdir = str(base[..], "/plugins");
    let _ = make_dir(base[..]);
    let _ = make_dir(pdir[..]);
    var wasm_ok:      u8[>..] = [];
    var wasm_loop:    u8[>..] = [];
    var wasm_bad_ver: u8[>..] = [];
    build_test_vis_wasm(wasm_ok, 1, false);
    build_test_vis_wasm(wasm_loop, 1, true);
    build_test_vis_wasm(wasm_bad_ver, 2, false);
    assert(write_file_atomic(str(pdir[..], "/01_valid.wasm"), wasm_ok[..]));
    assert(write_file_atomic(str(pdir[..], "/02_loop.wasm"), wasm_loop[..]));
    assert(write_file_atomic(str(pdir[..], "/03_bad_ver.wasm"), wasm_bad_ver[..]));
    assert(write_file_atomic(str(pdir[..], "/04_bad_magic.wasm"), "NOT_WASM_HEADER"));

    // Empty directory check before scanning populated dir
    let empty_dir = str(base[..], "/empty_plugins");
    let _ = make_dir(empty_dir[..]);
    var empty_reg = kometa_tui::WasmPluginRegistry { .. };
    assert(kometa_tui::vis_plugin_scan_dir(empty_reg, empty_dir[..]) == 0);

    // Populated directory rejects bad magic & bad version cleanly
    var reg = kometa_tui::WasmPluginRegistry { .. };
    let cnt = kometa_tui::vis_plugin_scan_dir(reg, pdir[..]);
    assert(cnt == 2 && reg.count == 2);
    assert(kometa_tui::vis_plugin_entry_name(reg.entries[0]) == "SineTest");
    assert(kometa_tui::vis_plugin_entry_name(reg.entries[1]) == "SpinLoop");

    // Valid plugin render writes expected RGBA pixels via HostRouter sinf + levels_l[0]
    var pool = kometa_tui::WasmSlotPool { .. };
    var surf = loon::Surface { .. };
    defer kometa_tui::vis_plugin_free_all(pool);
    assert(kometa_tui::vis_plugin_render_slot(pool, reg, 0, 0, 32, 16, 16.0, 0.5, m.vis, true, chrome, pal, surf));
    assert(pool.slots[0].loaded && !pool.slots[0].faulted);
    assert(surf.width == 32 && surf.height == 16);
    let px0, ok_p0 = loon::surface_get(surf, 0, 0);
    let px5, ok_p5 = loon::surface_get(surf, 5, 4);
    assert(ok_p0 && ok_p5);
    assert(px0.red >= 200 && px0.green > 100 && px0.blue == 0 && px0.alpha == 255);
    assert(px5.blue == 20 && px5.alpha == 255);

    // Rapid resize 50 times reuses framebuffer without hitting 64-page OOM
    for k in 50 {
        let rw = 24 + ((k * 7) % 80);
        let rh = 12 + ((k * 5) % 36);
        assert(kometa_tui::vis_plugin_render_slot(pool, reg, 0, 0, rw as i32, rh as i32, 16.0, 1.0 + k * 0.03, m.vis, true, chrome, pal, surf));
        assert(surf.width == (rw as i32) && surf.height == (rh as i32));
    }
    assert(pool.slots[0].mem_pages < kometa_tui::VIS_PLUGIN_MAX_PAGES);

    // Infinite-loop plugin traps cleanly with OutOfFuel into per-slot fault state
    assert(!kometa_tui::vis_plugin_render_slot(pool, reg, 1, 1, 20, 10, 16.0, 0.1, m.vis, true, chrome, pal, surf));
    assert(pool.slots[1].faulted);
    let ferr = kometa_ipc::ipc_text(pool.slots[1].fault_msg[..], pool.slots[1].fault_len);
    assert(find(ferr, "OutOfFuel") >= 0);

    // Slot 0 keeps rendering cleanly after slot 1 trapped
    assert(kometa_tui::vis_plugin_render_slot(pool, reg, 0, 0, 24, 12, 16.0, 2.0, m.vis, true, chrome, pal, surf));
}
fn test_ui_empty_fault_cycling_and_cap() {
    var m = kometa_tui::TuiModel { .. };
    seed_plugin_test_model(m);
    kometa_tui::tui_widgets_init();
    kometa_tui::g_wasm_reg = kometa_tui::WasmPluginRegistry { .. };
    kometa_tui::vis_plugin_free_all(kometa_tui::g_wasm_pool);
    defer kometa_tui::vis_plugin_free_all(kometa_tui::g_wasm_pool);

    // Empty registry renders clear empty-state banner inside WasmPlugin tile
    var f = loon::Frame { .. };
    var out: u8[>..] = [];
    var node0 = kometa_tui::VisSplitNode {
        kind:   kometa_tui::VisNodeKind.Leaf,
        widget: kometa_tui::VisWidgetKind.WasmPlugin,
        ..
    };
    assert(loon::begin(f, 60, 16));
    kometa_tui::tui_draw_vis_widget(f, loon::Rect { 0, 0, 60, 16 }, node0, m, true, 0);
    loon::snapshot(f, out);
    assert(find(out[..], "No .wasm plugins") >= 0);

    // Populate global registry from temp plugins dir
    let base = str(".lit/cache/vis_plugins_test_", kometa_ipc::proc_pid());
    let pdir = str(base[..], "/plugins");
    assert(kometa_tui::vis_plugin_scan_dir(kometa_tui::g_wasm_reg, pdir[..]) == 2);

    // Dual-pane: pane 0 = SineTest (0), pane 1 = SpinLoop (1) -> pane 1 shows OutOfFuel banner while pane 0 succeeds
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.DualCol);
    var leaves: i8[9] = [-1; 9];
    let lcnt = kometa_tui::vis_layout_collect_leaves(m.vis_layout, leaves);
    assert(lcnt == 2);
    let l0 = leaves[0] as i64;
    let l1 = leaves[1] as i64;
    m.vis_layout.nodes[l0].widget = kometa_tui::VisWidgetKind.WasmPlugin;
    m.vis_layout.nodes[l0].plugin_idx = 0;
    m.vis_layout.nodes[l1].widget = kometa_tui::VisWidgetKind.WasmPlugin;
    m.vis_layout.nodes[l1].plugin_idx = 1;
    m.vis_layout.active_leaf = l0 as! i8;

    assert(loon::begin(f, 120, 30));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "SineTest") >= 0);
    assert(find(out[..], "OutOfFuel") >= 0);

    // 5 concurrent WasmPlugin panes cap active instances at 4
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.Grid3x2);
    let lcnt6 = kometa_tui::vis_layout_collect_leaves(m.vis_layout, leaves);
    assert(lcnt6 == 6);
    for i in 5 {
        let li = leaves[i] as i64;
        m.vis_layout.nodes[li].widget = kometa_tui::VisWidgetKind.WasmPlugin;
        m.vis_layout.nodes[li].plugin_idx = 0;
    }
    kometa_tui::vis_plugin_free_all(kometa_tui::g_wasm_pool);
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(find(out[..], "Max 4 active WASM") >= 0);

    // Regression: when leaves 1..4 hold the 4 active slots and leaf 0 switches to WasmPlugin,
    // leaves 1..4 retain their existing instances with zero eviction/re-compile and leaf 0 gets the cap.
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.Grid3x2);
    let lcnt_dom = kometa_tui::vis_layout_collect_leaves(m.vis_layout, leaves);
    assert(lcnt_dom == 6);
    for i in 1..5 {
        let li = leaves[i] as i64;
        m.vis_layout.nodes[li].widget = kometa_tui::VisWidgetKind.WasmPlugin;
        m.vis_layout.nodes[li].plugin_idx = 0;
    }
    kometa_tui::vis_plugin_free_all(kometa_tui::g_wasm_pool);
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    assert(kometa_tui::g_wasm_pool.load_count == 4);
    for i in 4 {
        assert(kometa_tui::g_wasm_pool.slots[i].loaded);
        assert(kometa_tui::g_wasm_pool.slots[i].pane_id == leaves[i + 1]);
    }

    // Switch lower-index leaf 0 to WasmPlugin: must NOT cascade-evict or re-compile leaves 1..4
    let l_zero: i64 = leaves[0];
    m.vis_layout.nodes[l_zero].widget = kometa_tui::VisWidgetKind.WasmPlugin;
    m.vis_layout.nodes[l_zero].plugin_idx = 0;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    loon::snapshot(f, out);
    assert(kometa_tui::g_wasm_pool.load_count == 4);
    for i in 4 {
        assert(kometa_tui::g_wasm_pool.slots[i].loaded);
        assert(kometa_tui::g_wasm_pool.slots[i].pane_id == leaves[i + 1]);
    }
    assert(find(out[..], "Max 4 active WASM") >= 0);

    // Switch leaf 4 off WasmPlugin: leaf 0 reuses only leaf 4's stale slot; leaves 1..3 keep theirs
    m.vis_layout.nodes[leaves[4]].widget = kometa_tui::VisWidgetKind.SpecBars;
    assert(loon::begin(f, 120, 34));
    kometa_tui::tui_paint(m, f);
    assert(kometa_tui::g_wasm_pool.load_count == 5);
    assert(kometa_tui::g_wasm_pool.slots[3].pane_id == l_zero);
    for i in 3 {
        assert(kometa_tui::g_wasm_pool.slots[i].pane_id == leaves[i + 1]);
    }

    // Cycle plugin_idx with ')' and '(' in active WasmPlugin pane
    kometa_tui::vis_layout_apply_preset(m.vis_layout, kometa_tui::VisLayoutPreset.Solo1x1);
    let al = m.vis_layout.active_leaf as i64;
    m.vis_layout.nodes[al].widget = kometa_tui::VisWidgetKind.WasmPlugin;
    m.vis_layout.nodes[al].plugin_idx = 0;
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
    assert(m.vis_layout.nodes[al].plugin_idx == 1);
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "(q"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[al].plugin_idx == 0);

    // 'S' wraps % 5 on WasmPlugin so SurfaceMode.Braille (4) is reachable via keyboard
    m.vis_layout.nodes[al].surface_mode = 3;
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Sq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[al].surface_mode == 4);
    assert(loon_terminal::run<loon_test::Session>(opts) { sess =>
        assert(loon_test::send(sess, "Sq"));
        assert(kometa_tui::tui_run(sess, m, 15));
        true
    });
    assert(m.vis_layout.nodes[al].surface_mode == 0);
}

fn append_f32_bits(dst: u8[>..]&, bits: u32) {
    dst.push(0x43);
    dst.push((bits & 0xFF) as u8);
    dst.push(((bits >> 8) & 0xFF) as u8);
    dst.push(((bits >> 16) & 0xFF) as u8);
    dst.push(((bits >> 24) & 0xFF) as u8);
}

fn append_math_store(b: u8[>..]&, fn_idx: u8, off: u8, x_bits: u32, y_bits: u32, two_args: bool) {
    b.push(0x20); b.push(1);
    append_f32_bits(b, x_bits);
    if two_args { append_f32_bits(b, y_bits); }
    b.push(0x10); b.push(fn_idx);
    b.push(0x38); b.push(0x02); b.push(off);
}

fn build_math_test_wasm(out: u8[>..]&, x_bits: u32, y_bits: u32) {
    out.clear();
    let hdr: u8[8] = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00];
    out.append(hdr[..]);
    let types: u8[31] = [
        5,
        0x60, 1, 0x7D, 1, 0x7D,
        0x60, 0, 1, 0x7F,
        0x60, 2, 0x7F, 0x7F, 1, 0x7F,
        0x60, 5, 0x7F, 0x7F, 0x7F, 0x7F, 0x7D, 1, 0x7F,
        0x60, 2, 0x7D, 0x7D, 1, 0x7D,
    ];
    append_wasm_sec(out, 1, types[..]);

    var imp: u8[>..] = [];
    imp.push(5);
    let mnames: const u8[:][5] = ["sinf", "cosf", "sqrtf", "powf", "atan2f"];
    let mtypes: u8[5]          = [0, 0, 0, 4, 4];
    for i in 5 {
        imp.push(3); imp.append("env");
        imp.push(mnames[i].len as u8); imp.append(mnames[i]);
        imp.push(0x00); imp.push(mtypes[i]);
    }
    append_wasm_sec(out, 2, imp[..]);
    let funcs: u8[7] = [6, 1, 1, 2, 2, 3, 2];
    append_wasm_sec(out, 3, funcs[..]);
    let mem: u8[3] = [1, 0x00, 1];
    append_wasm_sec(out, 5, mem[..]);

    var exp: u8[>..] = [];
    exp.push(7);
    exp.push(6); exp.append("memory"); exp.push(0x02); exp.push(0);
    exp.push(22); exp.append("kometa_vis_api_version"); exp.push(0x00); exp.push(5);
    exp.push(22); exp.append("kometa_vis_alloc_input"); exp.push(0x00); exp.push(6);
    exp.push(15); exp.append("kometa_vis_init"); exp.push(0x00); exp.push(7);
    exp.push(17); exp.append("kometa_vis_resize"); exp.push(0x00); exp.push(8);
    exp.push(17); exp.append("kometa_vis_render"); exp.push(0x00); exp.push(9);
    exp.push(15); exp.append("kometa_vis_name"); exp.push(0x00); exp.push(10);
    append_wasm_sec(out, 7, exp[..]);

    var code: u8[>..] = [];
    code.push(6);
    let b0: u8[4] = [0, 0x41, 1, 0x0B];
    let b1: u8[5] = [0, 0x41, 0x80, 0x10, 0x0B];
    let b2: u8[5] = [0, 0x41, 0x80, 0x20, 0x0B];
    gosling::encode_u32_leb(b0.len as! u32, code); code.append(b0[..]);
    gosling::encode_u32_leb(b1.len as! u32, code); code.append(b1[..]);
    gosling::encode_u32_leb(b2.len as! u32, code); code.append(b2[..]);
    gosling::encode_u32_leb(b2.len as! u32, code); code.append(b2[..]);

    var b5: u8[>..] = [];
    b5.push(0);
    append_math_store(b5, 0, 0, x_bits, y_bits, false);
    append_math_store(b5, 1, 4, x_bits, y_bits, false);
    append_math_store(b5, 2, 8, x_bits, y_bits, false);
    append_math_store(b5, 3, 12, x_bits, y_bits, true);
    append_math_store(b5, 4, 16, x_bits, y_bits, true);
    append_math_store(b5, 3, 20, binary::bits_of_f32(-2.0), x_bits, true);
    b5.push(0x41); b5.push(0); b5.push(0x0B);
    gosling::encode_u32_leb(b5.len as! u32, code); code.append(b5[..]);

    let b6: u8[4] = [0, 0x41, 0, 0x0B];
    gosling::encode_u32_leb(b6.len as! u32, code); code.append(b6[..]);
    append_wasm_sec(out, 10, code[..]);
}

fn px_to_f32(px: loon::Pixel) -> f32 {
    let bits = px.red | ((px.green as u32) << 8) | ((px.blue as u32) << 16) | ((px.alpha as u32) << 24);
    return binary::f32_of_bits(bits);
}

fn test_host_math_imports_and_extreme_inputs() {
    kometa_tui::tui_theme_ensure_init();
    var m = kometa_tui::TuiModel { .. };
    seed_plugin_test_model(m);
    let pal = kometa_tui::tui_theme_get(0).palette;
    let chrome = kometa_tui::tui_theme_get(0).chrome;
    let pdir = str(".lit/cache/vis_math_test_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    let _ = make_dir(pdir[..]);

    var w_norm: u8[>..] = [];
    var w_huge: u8[>..] = [];
    var w_nan:  u8[>..] = [];
    build_math_test_wasm(w_norm, binary::bits_of_f32(4.0), binary::bits_of_f32(3.0));
    build_math_test_wasm(w_huge, binary::bits_of_f32(1e25), binary::bits_of_f32(1e25));
    build_math_test_wasm(w_nan, 0x7FC00000, 0x7FC00000);
    assert(write_file_atomic(str(pdir[..], "/01_norm.wasm"), w_norm[..]));
    assert(write_file_atomic(str(pdir[..], "/02_huge.wasm"), w_huge[..]));
    assert(write_file_atomic(str(pdir[..], "/03_nan.wasm"), w_nan[..]));

    var reg = kometa_tui::WasmPluginRegistry { .. };
    assert(kometa_tui::vis_plugin_scan_dir(reg, pdir[..]) == 3);
    var pool = kometa_tui::WasmSlotPool { .. };
    var surf = loon::Surface { .. };
    defer kometa_tui::vis_plugin_free_all(pool);

    for slot_i in 3 {
        assert(kometa_tui::vis_plugin_render_slot(pool, reg, slot_i, slot_i as! i16, 8, 1, 16.0, 0.5, m.vis, true, chrome, pal, surf));
        for px_i in 6 {
            let px, ok = loon::surface_get(surf, px_i as i32, 0);
            assert(ok && kometa_dsp::dsp_is_finite_f32(px_to_f32(px)));
        }
        if slot_i == 0 {
            assert(abs(px_to_f32(surf.pixels[0]) - (kometa_dsp::dsp_sin(4.0) as f32)) < 0.001);
            assert(abs(px_to_f32(surf.pixels[1]) - (kometa_dsp::dsp_cos(4.0) as f32)) < 0.001);
            assert(abs(px_to_f32(surf.pixels[2]) - 2.0) < 0.001);
            assert(abs(px_to_f32(surf.pixels[3]) - 64.0) < 0.01);
            assert(abs(px_to_f32(surf.pixels[4]) - (kometa_dsp::biquad_atan2(4.0, 3.0) as f32)) < 0.001);
            assert(abs(px_to_f32(surf.pixels[5]) - 16.0) < 0.01);
        } else if slot_i == 1 {
            assert(abs(px_to_f32(surf.pixels[0])) < 0.001);
            assert(abs(px_to_f32(surf.pixels[1]) - 1.0) < 0.001);
            assert(px_to_f32(surf.pixels[2]) > 1e12);
            assert(abs(px_to_f32(surf.pixels[4]) - (kometa_dsp::DSP_PI / 4.0)) < 0.01);
            assert(abs(px_to_f32(surf.pixels[5])) < 0.001);
        }
    }
}

fn main() {
    test_pack_input_1408_layout();
    test_scan_render_resize_and_fault_isolation();
    test_ui_empty_fault_cycling_and_cap();
    test_host_math_imports_and_extreme_inputs();
    print("tui vis plugins tests ok\n");
}
