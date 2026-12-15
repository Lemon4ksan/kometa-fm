// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tui uikit tests ok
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

fn push_be32<B>(out: B&, v: u32) {
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_le16<B>(out: B&, v: u16) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
}

fn png_crc32(buf: const u8[:]) -> u32 {
    var c: u32 = 0xFFFFFFFF;
    for b in buf {
        c ^= b;
        for _ in 8 {
            c = if (c & 1) != 0 { (c >> 1) ^ 0xEDB88320 } else { c >> 1 };
        }
    }
    return c ^ 0xFFFFFFFF;
}

fn png_adler32(buf: const u8[:]) -> u32 {
    var s1: u32 = 1;
    var s2: u32 = 0;
    for b in buf {
        s1 = (s1 + b) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    return (s2 << 16) | s1;
}

fn append_png_chunk<B>(dst: B&, tag: const u8[:], payload: const u8[:]) {
    push_be32(dst, payload.len as! u32);
    let crc_start = dst.len;
    dst.append(tag);
    if payload.len > 0 { dst.append(payload); }
    push_be32(dst, png_crc32(dst[crc_start..]));
}

// Builds an uncompressed stored-DEFLATE PNG supporting images > 64 KiB (e.g. 256x256 RGBA).
fn make_test_png_rgba<B>(w: i32, h: i32, split_vivid_half: bool, r: u8, g: u8, b: u8, out: B&) {
    out.clear();
    let sig: u8[8] = [137, 80, 78, 71, 13, 10, 26, 10];
    out.append(sig[..]);

    var ihdr: u8[..16] = [];
    push_be32(ihdr, w as! u32);
    push_be32(ihdr, h as! u32);
    ihdr.push(8);
    ihdr.push(6);
    ihdr.push(0);
    ihdr.push(0);
    ihdr.push(0);
    append_png_chunk(out, "IHDR", ihdr[..]);

    var raw: u8[>..] = [];
    for y in h {
        raw.push(0);
        for x in w {
            if split_vivid_half && x >= w / 2 {
                // Desaturated dark gray on right half so dominant tint weights vivid left half.
                raw.push(60);
                raw.push(60);
                raw.push(60);
                raw.push(255);
            } else {
                raw.push(r);
                raw.push(g);
                raw.push(b);
                raw.push(255);
            }
        }
    }

    var zbuf: u8[>..] = [];
    zbuf.push(0x78);
    zbuf.push(0x01);
    var off: i64 = 0;
    while off < raw.len {
        let rem = raw.len - off;
        let blk = min(rem, 65535);
        let is_final: u8 = if off + blk >= raw.len { 1 } else { 0 };
        zbuf.push(is_final);
        push_le16(zbuf, blk as! u16);
        push_le16(zbuf, (~(blk as! u32) & 0xFFFF) as! u16);
        zbuf.append(raw[off..(off + blk)]);
        off += blk;
    }
    push_be32(zbuf, png_adler32(raw[..]));

    append_png_chunk(out, "IDAT", zbuf[..]);
    append_png_chunk(out, "IEND", "");
}

fn make_key_event(code: loon_terminal::KeyCode, ch: i64 = 0, shift: bool = false) -> loon_terminal::Event {
    return loon_terminal::Event.Key {
        key: loon_terminal::Key {
            code:      code,
            scalar:    ch,
            modifiers: loon_terminal::Modifiers { shift: shift, .. },
            action:    loon_terminal::KeyAction.Press,
            ..
        },
    };
}

fn make_mouse_click(x: i32, y: i32) -> loon_terminal::Event {
    return loon_terminal::Event.Mouse {
        mouse: loon_terminal::Mouse {
            x:      x,
            y:      y,
            action: loon_terminal::MouseAction.Press,
            button: loon_terminal::MouseButton.Left,
            ..
        },
    };
}

fn test_window_modal_and_hits() {
    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 80, 24));
    var hits = kometa_tui::UiHitRegistry { .. };

    // Background hitbox covered by centered modal.
    let bg_r = loon::Rect { 20, 6, 40, 12 };
    assert(hits.add(bg_r, "bg_item", kometa_tui::UiHitRole.Custom, 1, 0, true));

    let lay = kometa_tui::ui_modal(
        frame,
        frame.area,
        "Sources Settings",
        46,
        14,
        hits,
        "Esc:Close",
        "modal_close",
        20,
        4,
        10,
    );
    assert(lay.outer.width == 46 && lay.outer.height == 14);
    assert(lay.inner.width > 0 && lay.inner.height > 0);
    assert(lay.close_rect.width == 3);

    var snap: u8[>..] = [];
    loon::snapshot(frame, snap);
    assert(find(snap[..], "Sources Settings") >= 0);
    assert(find(snap[..], "Esc:Close") >= 0);
    assert(find(snap[..], "[X]") >= 0);

    // Topmost close button wins inside modal top-right.
    let cx = lay.close_rect.x + 1;
    let cy = lay.close_rect.y;
    assert(hits.hit_id(cx, cy) == "modal_close");
    let cr, ok_cr = hits.rect_of("modal_close");
    assert(ok_cr && cr.x == lay.close_rect.x && cr.y == lay.close_rect.y);

    // Underlying background box still found outside close rect.
    assert(hits.hit_id(25, 10) == "bg_item");

    hits.clear();
    assert(hits.count == 0);
    assert(hits.hit_test(cx, cy) == -1);
}

fn test_menu_navigation_and_click() {
    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 40, 10));
    var hits = kometa_tui::UiHitRegistry { .. };
    var ms = kometa_tui::UiMenuState { .. };
    let items: const u8[:][6] = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot"];

    kometa_tui::ui_menu(frame, loon::Rect { 2, 1, 24, 3 }, items[..], ms, hits, kometa_tui::UiMenuOptions {
        id_prefix: "src_menu",
        ..
    });
    var snap: u8[>..] = [];
    loon::snapshot(frame, snap);
    assert(find(snap[..], "> Alpha") >= 0);
    assert(find(snap[..], "Charlie") >= 0);
    assert(find(snap[..], "Delta") < 0);

    let r1 = kometa_tui::ui_menu_handle_event(ms, 6, make_key_event(loon_terminal::KeyCode.Down));
    assert(r1.changed && !r1.activated && r1.index == 1);

    let r_end = kometa_tui::ui_menu_handle_event(ms, 6, make_key_event(loon_terminal::KeyCode.End));
    assert(r_end.changed && r_end.index == 5);

    // Wrap forward from End -> 0.
    let r_wrap = kometa_tui::ui_menu_handle_event(ms, 6, make_key_event(loon_terminal::KeyCode.Down));
    assert(r_wrap.changed && r_wrap.index == 0);

    // Re-paint and click second visible row ("Bravo").
    hits.clear();
    assert(loon::begin(frame, 40, 10));
    kometa_tui::ui_menu(frame, loon::Rect { 2, 1, 24, 3 }, items[..], ms, hits, kometa_tui::UiMenuOptions {
        id_prefix: "src_menu",
        ..
    });
    let row_r, ok_r = hits.rect_of("src_menu:1");
    assert(ok_r);
    let r_clk = kometa_tui::ui_menu_handle_event(ms, 6, make_mouse_click(row_r.x + 2, row_r.y));
    assert(r_clk.activated && r_clk.index == 1);

    let r_ent = kometa_tui::ui_menu_handle_event(ms, 6, make_key_event(loon_terminal::KeyCode.Enter));
    assert(r_ent.activated && r_ent.index == 1);
}

fn test_widgets_and_transport_bar() {
    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 90, 20));
    var hits = kometa_tui::UiHitRegistry { .. };

    let b_r = kometa_tui::ui_button(frame, loon::Rect { 2, 1, 18, 1 }, "btn_conn", "Connect", hits, false, true, false, "accent");
    let p_r = kometa_tui::ui_pill(frame, loon::Rect { 22, 1, 14, 1 }, "pill_eq", "EQ:ON", hits, true, false, "ok");
    let t_r = kometa_tui::ui_toggle(frame, loon::Rect { 2, 2, 24, 1 }, "tog_norm", "Normalize", true, hits);
    assert(b_r.width > 0 && p_r.width > 0 && t_r.width > 0);

    let bw = kometa_tui::ui_badge(frame, loon::Rect { 38, 1, 16, 1 }, "LOSSLESS", "ok");
    assert(bw == 10);
    kometa_tui::ui_kv_row(frame, loon::Rect { 2, 3, 40, 1 }, "Source", "Spotify Connect", 10, "accent");
    let s_r = kometa_tui::ui_select(frame, loon::Rect { 2, 4, 36, 1 }, "sel_dev", "Output", "Speakers", hits, false);
    assert(s_r.width > 0);
    kometa_tui::ui_progress(frame, loon::Rect { 2, 5, 36, 1 }, 0.5, "50%");
    let sl_r = kometa_tui::ui_slider(frame, loon::Rect { 2, 6, 36, 1 }, "sl_vol", "Gain", 75.0, 0.0, 100.0, hits, true);
    assert(sl_r.width > 0);
    kometa_tui::ui_divider(frame, loon::Rect { 2, 7, 40, 1 }, "Transport");

    var ed_plain = loon::Editor { .. };
    loon::editor_set(ed_plain, "Living Room");
    let inp_r = kometa_tui::ui_text_input(frame, loon::Rect { 2, 8, 40, 1 }, "inp_name", ed_plain, false, hits, "Device", "Name");
    assert(inp_r.width > 0);

    var ed_sec = loon::Editor { .. };
    loon::editor_set(ed_sec, "super_secret_token");
    let sec_r = kometa_tui::ui_secret_input(frame, loon::Rect { 2, 9, 44, 1 }, "inp_sec", ed_sec, true, hits, "API Key", "Secret");
    assert(sec_r.width > 0);

    var ed_saved = loon::Editor { .. };
    let _ = kometa_tui::ui_secret_input(frame, loon::Rect { 2, 10, 44, 1 }, "inp_saved", ed_saved, false, hits, "", "Saved", true);

    let ts_wide = kometa_tui::UiTransportState {
        playing:     true,
        paused:      false,
        shuffle:     true,
        repeat_mode: 1,
        ..
    };
    let tbar_r = kometa_tui::ui_transport_bar(frame, loon::Rect { 2, 12, 80, 1 }, ts_wide, hits);
    assert(tbar_r.width > 0);

    var snap: u8[>..] = [];
    loon::snapshot(frame, snap);
    assert(find(snap[..], "[ Connect ]") >= 0);
    assert(find(snap[..], "[EQ:ON]") >= 0);
    assert(find(snap[..], "[x] Normalize") >= 0);
    assert(find(snap[..], "LOSSLESS") >= 0);
    assert(find(snap[..], "Source:") >= 0);
    assert(find(snap[..], "Spotify Connect") >= 0);
    assert(find(snap[..], "< Speakers >") >= 0);
    assert(find(snap[..], "50%") >= 0);
    assert(find(snap[..], "75.0") >= 0);
    assert(find(snap[..], "Transport") >= 0);
    assert(find(snap[..], "Living Room") >= 0);
    assert(find(snap[..], "super_secret_token") < 0);
    assert(find(snap[..], "****") >= 0);
    assert(find(snap[..], "**** (saved)") >= 0);
    assert(find(snap[..], "[Shuffle]") >= 0);
    assert(find(snap[..], "[|| Pause]") >= 0);
    assert(find(snap[..], "[Repeat:1]") >= 0);

    let tp_r, ok_tp = hits.rect_of("transport_play");
    assert(ok_tp && hits.hit_id(tp_r.x + 1, tp_r.y) == "transport_play");
    let ts_r, ok_ts = hits.rect_of("transport_shuffle");
    assert(ok_ts && hits.hit_id(ts_r.x + 1, ts_r.y) == "transport_shuffle");

    // Compact transport bar layout (< 58 cols).
    var cf = loon::Frame { .. };
    assert(loon::begin(cf, 44, 4));
    var chits = kometa_tui::UiHitRegistry { .. };
    let ts_cmp = kometa_tui::UiTransportState {
        playing:     false,
        shuffle:     false,
        repeat_mode: 2,
        ..
    };
    let _ = kometa_tui::ui_transport_bar(cf, loon::Rect { 0, 1, 44, 1 }, ts_cmp, chits);
    loon::snapshot(cf, snap);
    assert(find(snap[..], "[Shuf]") >= 0);
    assert(find(snap[..], "[|>]") >= 0);
    assert(find(snap[..], "[Rep:A]") >= 0);
}

fn test_cover_art_256_cache_tint_and_draw() {
    assert(kometa_tui::native_cover_probe() == 1);

    // 256x256 PNG with vivid red left half and dark gray right half -> full 262,144 byte RGBA cache.
    var png256: u8[>..] = [];
    make_test_png_rgba(256, 256, true, 220, 40, 40, png256);

    var cache = kometa_tui::CoverArtCache { .. };
    let remote_url = "https://i.scdn.co/image/test256.png";
    assert(kometa_tui::cover_set_memory_bytes(cache, remote_url, png256[..]));
    assert(cache.loaded && cache.has_pixels);
    assert(cache.width == 256 && cache.height == 256);
    assert(cache.memory_bytes == 262144);
    assert(cache.tint_rgb != 0);

    // Vivid red half dominates over gray half, so red channel exceeds green/blue in muted tint.
    let tr = (cache.tint_rgb >> 16) & 255;
    let tg = (cache.tint_rgb >> 8) & 255;
    let tb = cache.tint_rgb & 255;
    assert(tr > tg && tr > tb);

    kometa_tui::tui_theme_ensure_init();
    let fallback_st = kometa_tui::g_ui_styles.deck;
    let tinted = kometa_tui::cover_tint_style(cache, fallback_st);
    assert(tinted.bg != fallback_st.bg);

    kometa_tui::g_ui_theme.chrome.use_terminal_palette = true;
    let term_fb = kometa_tui::cover_tint_style(cache, fallback_st);
    assert(term_fb.bg == fallback_st.bg);
    kometa_tui::g_ui_theme.chrome.use_terminal_palette = false;

    // Cache hit for same https URL AND preservation when probing virtual `spotify:track:` URI.
    assert(kometa_tui::tui_cover_ensure_loaded(cache, remote_url, 256, 256));
    assert(cache.width == 256 && cache.height == 256 && cache.memory_bytes == 262144);
    assert(kometa_tui::tui_cover_ensure_loaded(cache, "spotify:track:6rqhFgbbKwnb9MLmUQDhG6", 256, 256));
    assert(cache.has_pixels && cache.memory_bytes == 262144);

    // Aspect-ratio scaling: 128x256 (1:2 portrait) rendered into 16x8 cells (16x16 pixels) centers as 8x16.
    var png_tall: u8[>..] = [];
    make_test_png_rgba(128, 256, false, 30, 180, 210, png_tall);
    var tall_cache = kometa_tui::CoverArtCache { .. };
    assert(kometa_tui::cover_set_memory_bytes(tall_cache, "https://i.scdn.co/tall.png", png_tall[..]));
    assert(tall_cache.width == 128 && tall_cache.height == 256);
    assert(tall_cache.memory_bytes == 128 * 256 * 4);

    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 20, 12));
    var surf = loon::Surface { .. };
    kometa_tui::tui_cover_draw_from_cache(frame, loon::Rect { 2, 1, 16, 8 }, tall_cache, false, 0, surf);
    assert(surf.width == 16 && surf.height == 16);
    let left_margin, ok_lm = loon::surface_get(surf, 1, 8);
    assert(ok_lm && left_margin.alpha == 0);
    let center_px, ok_cp = loon::surface_get(surf, 8, 8);
    assert(ok_cp && center_px.red == 30 && center_px.green == 180 && center_px.blue == 210 && center_px.alpha == 255);
}

fn test_declarative_ui_json_and_events() {
    var jbuf: u8[>..] = [];
    jbuf.append("{\"type\":\"plugin_ui\",\"id\":\"soloist\",\"revision\":3,\"root\":{");
    jbuf.append("\"kind\":\"window\",\"id\":\"win_main\",\"title\":\"Soloist Connect\",\"value\":\"Tab:Cycle\",\"action\":\"close\",\"children\":[");
    jbuf.append("{\"kind\":\"row\",\"children\":[");
    jbuf.append("{\"kind\":\"cover\",\"id\":\"art\",\"value\":\"https://i.scdn.co/image/ui256.png\"},");
    jbuf.append("{\"kind\":\"col\",\"children\":[");
    jbuf.append("{\"kind\":\"text\",\"id\":\"hdr\",\"label\":\"Playback Active\",\"variant\":\"ok\"},");
    jbuf.append("{\"kind\":\"kv\",\"label\":\"Device\",\"value\":\"Studio DAC\",\"variant\":\"accent\"},");
    jbuf.append("{\"kind\":\"progress\",\"label\":\"60%\",\"value\":0.6}");
    jbuf.append("]}");
    jbuf.append("]},");
    jbuf.append("{\"kind\":\"divider\",\"label\":\"Controls\"},");
    jbuf.append("{\"kind\":\"row\",\"children\":[");
    jbuf.append("{\"kind\":\"button\",\"id\":\"btn_pair\",\"label\":\"Pair\",\"action\":\"pair\",\"value\":\"start\",\"variant\":\"accent\"},");
    jbuf.append("{\"kind\":\"button\",\"id\":\"btn_dis\",\"label\":\"Locked\",\"action\":\"locked\",\"disabled\":true},");
    jbuf.append("{\"kind\":\"toggle\",\"id\":\"tog_auto\",\"label\":\"Auto\",\"action\":\"set_auto\",\"checked\":false}");
    jbuf.append("]},");
    jbuf.append("{\"kind\":\"select\",\"id\":\"sel_q\",\"label\":\"Bitrate\",\"action\":\"set_bitrate\",\"options\":[\"96k\",\"160k\",\"320k\"],\"selected\":0},");
    jbuf.append("{\"kind\":\"slider\",\"id\":\"sl_vol\",\"label\":\"Vol\",\"action\":\"set_vol\",\"value\":50,\"min\":0,\"max\":100,\"step\":5},");
    jbuf.append("{\"kind\":\"input\",\"id\":\"inp_dev\",\"label\":\"Name\",\"action\":\"set_name\",\"value\":\"Kometa\",\"placeholder\":\"Device name\"},");
    jbuf.append("{\"kind\":\"input\",\"id\":\"inp_key\",\"label\":\"API Key\",\"action\":\"set_key\",\"value\":\"secret99\",\"secret\":true},");
    jbuf.append("{\"kind\":\"menu\",\"id\":\"mnu_dev\",\"action\":\"pick_dev\",\"options\":[\"Desk\",\"Living\",\"Studio\"],\"selected\":0}");
    jbuf.append("]}}");
    let plugin_ui_json = jbuf[..];

    var png_art: u8[>..] = [];
    make_test_png_rgba(64, 64, false, 40, 120, 230, png_art);
    var cover_cache = kometa_tui::CoverArtCache { .. };
    assert(kometa_tui::cover_set_memory_bytes(cover_cache, "https://i.scdn.co/image/ui256.png", png_art[..]));
    var surf = loon::Surface { .. };

    // 1. Direct JSON render path.
    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 76, 26));
    var state = kometa_tui::UiNodeState { .. };
    var hits = kometa_tui::UiHitRegistry { .. };
    assert(kometa_tui::ui_render_ui_json(frame, frame.area, plugin_ui_json, state, hits, cover_cache, surf));

    var snap: u8[>..] = [];
    loon::snapshot(frame, snap);
    assert(find(snap[..], "Soloist Connect") >= 0);
    assert(find(snap[..], "Playback Active") >= 0);
    assert(find(snap[..], "Device:") >= 0);
    assert(find(snap[..], "Studio DAC") >= 0);
    assert(find(snap[..], "60%") >= 0);
    assert(find(snap[..], "Controls") >= 0);
    assert(find(snap[..], "[ Pair ]") >= 0);
    assert(find(snap[..], "[ Locked ]") >= 0);
    assert(find(snap[..], "[ ] Auto") >= 0);
    assert(find(snap[..], "< 96k >") >= 0);
    assert(find(snap[..], "50.0") >= 0);
    assert(find(snap[..], "Kometa") >= 0);
    assert(find(snap[..], "secret99") < 0);
    assert(find(snap[..], "********") >= 0);
    assert(find(snap[..], "> Desk") >= 0);
    assert(cover_cache.has_pixels);

    // 2. Parsed UiTree + interactive events across every widget kind.
    var tree = kometa_ipc::UiTree { .. };
    var pid: u8[..64] = [];
    var rev: u64      = 0;
    assert(kometa_tui::ui_parse_json_tree(plugin_ui_json, tree, pid, rev));
    assert(pid[..] == "soloist" && rev == 3);

    state.reset();
    hits.clear();
    assert(loon::begin(frame, 76, 26));
    assert(kometa_tui::ui_render_tree(frame, frame.area, tree, state, hits, cover_cache, surf, true, rev));

    // Click enabled button -> emits `pair` + converts cleanly to `HostUiActionMsg`.
    let br, ok_b = hits.rect_of("btn_pair");
    assert(ok_b);
    let act_btn, h_btn = kometa_tui::ui_tree_handle_event(tree, state, hits, make_mouse_click(br.x + 1, br.y));
    assert(h_btn && act_btn.triggered);
    assert(act_btn.action_id_str() == "pair");
    assert(act_btn.value_str() == "start");
    let host_msg = act_btn.to_host_msg();
    var wire_json: u8[>..] = [];
    assert(kometa_ipc::host_ui_action_to_json(host_msg, wire_json));
    var parsed_msg = kometa_ipc::HostUiActionMsg { .. };
    assert(kometa_ipc::host_ui_action_from_json(wire_json[..], parsed_msg));
    assert(kometa_ipc::ipc_text(parsed_msg.action[..], parsed_msg.action_len) == "pair");

    // Click disabled button -> consumed without action.
    let dr, ok_d = hits.rect_of("btn_dis");
    assert(ok_d);
    let act_dis, h_dis = kometa_tui::ui_tree_handle_event(tree, state, hits, make_mouse_click(dr.x + 1, dr.y));
    assert(h_dis && !act_dis.triggered);

    // Click toggle -> checked flips false -> true.
    let tr, ok_t = hits.rect_of("tog_auto");
    assert(ok_t);
    let act_tog, h_tog = kometa_tui::ui_tree_handle_event(tree, state, hits, make_mouse_click(tr.x + 1, tr.y));
    assert(h_tog && act_tog.triggered && act_tog.checked && act_tog.value_str() == "true");

    // Click select -> index 0 -> 1 ("160k"), then Right key -> 2 ("320k").
    let sr, ok_s = hits.rect_of("sel_q");
    assert(ok_s);
    let act_sel1, h_s1 = kometa_tui::ui_tree_handle_event(tree, state, hits, make_mouse_click(sr.x + 1, sr.y));
    assert(h_s1 && act_sel1.triggered && act_sel1.selected_idx == 1 && act_sel1.value_str() == "160k");
    let act_sel2, h_s2 = kometa_tui::ui_tree_handle_event(tree, state, hits, make_key_event(loon_terminal::KeyCode.Right));
    assert(h_s2 && act_sel2.triggered && act_sel2.selected_idx == 2 && act_sel2.value_str() == "320k");

    // Click slider right edge -> 100.0, then Left key -> 95.0 (step=5).
    let slr, ok_sl = hits.rect_of("sl_vol");
    assert(ok_sl);
    let act_sl1, h_sl1 = kometa_tui::ui_tree_handle_event(tree, state, hits, make_mouse_click(slr.x + slr.width - 1, slr.y));
    assert(h_sl1 && act_sl1.triggered && act_sl1.num_value > 99.9);
    let act_sl2, h_sl2 = kometa_tui::ui_tree_handle_event(tree, state, hits, make_key_event(loon_terminal::KeyCode.Left));
    assert(h_sl2 && act_sl2.triggered && act_sl2.num_value > 94.9 && act_sl2.num_value < 95.1);

    // Click input, move to End, type '!' + paste "Pro" + Backspace + Enter -> "Kometa!Pr".
    let ir, ok_i = hits.rect_of("inp_dev");
    assert(ok_i);
    let _, h_iclk = kometa_tui::ui_tree_handle_event(tree, state, hits, make_mouse_click(ir.x, ir.y));
    assert(h_iclk && state.focused_id() == "inp_dev");
    let _, _ = kometa_tui::ui_tree_handle_event(tree, state, hits, make_key_event(loon_terminal::KeyCode.End));
    let _, _ = kometa_tui::ui_tree_handle_event(tree, state, hits, make_key_event(loon_terminal::KeyCode.Character, '!'));
    let _, _ = kometa_tui::ui_tree_handle_event(tree, state, hits, loon_terminal::Event.Paste, "Pro");
    let _, _ = kometa_tui::ui_tree_handle_event(tree, state, hits, make_key_event(loon_terminal::KeyCode.Backspace));
    assert(state.input_text("inp_dev") == "Kometa!Pr");
    let act_ent, h_ent = kometa_tui::ui_tree_handle_event(tree, state, hits, make_key_event(loon_terminal::KeyCode.Enter));
    assert(h_ent && act_ent.triggered && act_ent.action_id_str() == "set_name" && act_ent.value_str() == "Kometa!Pr");

    // Tab advances focus from `inp_dev` -> `inp_key` (secret input); typing adds char while staying masked on paint.
    let _, h_tab = kometa_tui::ui_tree_handle_event(tree, state, hits, make_key_event(loon_terminal::KeyCode.Tab));
    assert(h_tab && state.focused_id() == "inp_key");
    let _, _ = kometa_tui::ui_tree_handle_event(tree, state, hits, make_key_event(loon_terminal::KeyCode.Character, 'Z'));
    assert(state.input_text("inp_key") == "secret99Z");

    // Menu click on row 2 ("Studio").
    let mr, ok_m = hits.rect_of("mnu_dev:2");
    assert(ok_m);
    let act_m, h_m = kometa_tui::ui_tree_handle_event(tree, state, hits, make_mouse_click(mr.x + 1, mr.y));
    assert(h_m && act_m.triggered && act_m.action_id_str() == "pick_dev" && act_m.selected_idx == 2 && act_m.value_str() == "Studio");

    // Re-render reflects mutated state (`[x] Auto`, `320k`, `95.0`, `Kometa!Pr`, masked 9-star secret, `> Studio`).
    hits.clear();
    assert(loon::begin(frame, 76, 26));
    assert(kometa_tui::ui_render_tree(frame, frame.area, tree, state, hits, cover_cache, surf, true, rev));
    loon::snapshot(frame, snap);
    assert(find(snap[..], "[x] Auto") >= 0);
    assert(find(snap[..], "< 320k >") >= 0);
    assert(find(snap[..], "95.0") >= 0);
    assert(find(snap[..], "Kometa!Pr") >= 0);
    assert(find(snap[..], "secret99Z") < 0);
    assert(find(snap[..], "*********") >= 0);
    assert(find(snap[..], "> Studio") >= 0);

    // Window [X] close button click.
    let wr, ok_w = hits.rect_of("win_main");
    assert(ok_w);
    let act_w, h_w = kometa_tui::ui_tree_handle_event(tree, state, hits, make_mouse_click(wr.x + 1, wr.y));
    assert(h_w && act_w.triggered && act_w.action_id_str() == "close");

    // Bare UiNode JSON with `"type"` and `"title"` aliases also renders cleanly.
    let bare_json = "{\"type\":\"text\",\"title\":\"Bare Node Ready\",\"variant\":\"warn\"}";
    var bf = loon::Frame { .. };
    assert(loon::begin(bf, 32, 3));
    var bs = kometa_tui::UiNodeState { .. };
    var bh = kometa_tui::UiHitRegistry { .. };
    assert(kometa_tui::ui_render_ui_json(bf, bf.area, bare_json, bs, bh, cover_cache, surf));
    loon::snapshot(bf, snap);
    assert(find(snap[..], "Bare Node Ready") >= 0);
}

fn main() {
    test_window_modal_and_hits();
    test_menu_navigation_and_click();
    test_widgets_and_transport_bar();
    test_cover_art_256_cache_tint_and_draw();
    test_declarative_ui_json_and_events();
    print("tui uikit tests ok\n");
}
