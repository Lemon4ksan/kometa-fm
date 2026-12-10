// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Shared Loon color palette, single-thread widget owners, top transport bar, tabs,
// persistent right-hand stereo/LUFS meter rail (when width >= 90), and footer hints.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa from "..";
import kometa_ipc from "../ipc";

// Single UI-thread Loon widget owners (`root struct`s kept out of `TuiModel` and `tui_ws_worker`).
var g_eq_canvas:      loon::Canvas  = loon::Canvas { .. };
var g_vis_surface:    loon::Surface = loon::Surface { .. };
var g_vu_surface:     loon::Surface = loon::Surface { .. };
var g_cover_surface:  loon::Surface = loon::Surface { .. };
var g_vu_canvas:      loon::Canvas  = loon::Canvas { .. };
var g_scope_canvas:   loon::Canvas  = loon::Canvas { .. };
var g_gonio_canvas:   loon::Canvas  = loon::Canvas { .. };
var g_url_editor:     loon::Editor  = loon::Editor { .. };
var g_path_editor:    loon::Editor  = loon::Editor { .. };
var g_apo_editor:     loon::Editor  = loon::Editor { .. };
var g_num_editor:     loon::Editor  = loon::Editor { .. };
var g_pl_editor:      loon::Editor  = loon::Editor { .. };
var g_ui_hits:        UiHitRegistry = UiHitRegistry { .. };
var g_eq_preset_menu: UiMenuState   = UiMenuState { .. };

fn tui_widgets_init() {
    g_eq_canvas.width = 0;
    g_eq_canvas.height = 0;
    g_eq_canvas.cells.clear();
    g_vis_surface.width = 0;
    g_vis_surface.height = 0;
    g_vis_surface.pixels.clear();
    g_vu_surface.width = 0;
    g_vu_surface.height = 0;
    g_vu_surface.pixels.clear();
    g_cover_surface.width = 0;
    g_cover_surface.height = 0;
    g_cover_surface.pixels.clear();
    g_vu_canvas.width = 0;
    g_vu_canvas.height = 0;
    g_vu_canvas.cells.clear();
    g_scope_canvas.width = 0;
    g_scope_canvas.height = 0;
    g_scope_canvas.cells.clear();
    g_gonio_canvas.width = 0;
    g_gonio_canvas.height = 0;
    g_gonio_canvas.cells.clear();
    g_url_editor.value.clear();
    g_url_editor.caret = 0;
    g_path_editor.value.clear();
    g_path_editor.caret = 0;
    g_apo_editor.value.clear();
    g_apo_editor.caret = 0;
    g_num_editor.value.clear();
    g_num_editor.caret = 0;
    g_pl_editor.value.clear();
    g_pl_editor.caret = 0;
    g_ui_hits.clear();
    g_eq_preset_menu = UiMenuState { .. };
    tui_browser_reset();
    tui_theme_ensure_init();
    vis_plugin_free_all(g_wasm_pool);
    milk_pool_free_all(g_milk_pool);
}

fn tui_draw_num_editor(frame: loon::Frame&, rect: loon::Rect, m: const TuiModel&) {
    let st = if m.num_pristine {
        g_ui_styles.badge_pause
    } else {
        loon::Style { fg: g_ui_styles.deck.fg, bg: g_ui_styles.surface.bg, bold: true, .. }
    };
    loon::editor_draw(frame, rect, g_num_editor, loon::EditorOptions {
        multiline: false,
        focused:   true,
        style:     st,
        ..
    });
}

fn tui_deck_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.deck; }
fn tui_surface_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.surface; }

fn tui_bar_fg(hex: u32, is_bold: bool = false) -> loon::Style {
    tui_theme_ensure_init();
    if g_ui_theme.chrome.use_terminal_palette {
        return loon::Style { fg: loon::Color.Default, bg: loon::Color.Default, bold: is_bold, .. };
    }
    return loon::Style { fg: loon::rgb(hex), bg: loon::rgb(g_ui_theme.chrome.bg_surface), bold: is_bold, .. };
}

fn tui_cream_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.border_active; }
fn tui_amber_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.warn; }
fn tui_magenta_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.magenta; }
fn tui_accent_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.accent; }
fn tui_ok_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.ok; }
fn tui_warn_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.warn; }
fn tui_clip_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.clip; }
fn tui_dim_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.dim; }
fn tui_border_idle_style() -> loon::Style { tui_theme_ensure_init(); return g_ui_styles.border_idle; }

fn tui_reel_glyph(phase: f64) -> const u8[:] {
    let frames: const u8[:][8] = ["⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"];
    let idx = ((phase as! i64) % 8 + 8) % 8;
    return frames[idx];
}

fn tui_rave_gradient_pixel(norm_y: f64) -> loon::Pixel {
    tui_theme_ensure_init();
    return tui_theme_sample(g_ui_theme.palette, norm_y, VisColorMode.Amplitude);
}

fn tui_fmt_mmss(ms: u64, out: u8[>..]&) {
    out.clear();
    let total_s = ms / 1000;
    let mins = total_s / 60;
    let secs = total_s % 60;
    if mins < 10 { out.push('0'); }
    out.append(str(mins, ":"));
    if secs < 10 { out.push('0'); }
    out.append(str(secs));
}

fn tui_fmt_fixed1(v: f64, out: u8[>..]&) {
    out.clear();
    let vc = if v != v { 0.0 } else { v };
    let neg = vc < 0.0;
    let mag = if neg { -vc } else { vc };
    let tenths = (mag * 10.0 + 0.5) as! i64;
    let w = tenths / 10;
    let f = tenths % 10;
    if neg && tenths > 0 { out.push('-'); }
    out.append(str(w, ".", f));
}

// Formats `v` clamped to `[-99.9, +99.9]` as a fixed 6-byte signed decimal (`" -14.0"`, `"  +5.9"`).
fn tui_fmt_signed1(v: f64, out: u8[>..]&) {
    out.clear();
    let vc = if v != v { 0.0 } else { clamp(v, -99.9, 99.9) };
    let neg = vc < 0.0;
    let mag = if neg { -vc } else { vc };
    let tenths = clamp((mag * 10.0 + 0.5) as! i64, 0, 999);
    let w = tenths / 10;
    let f = tenths % 10;
    let sign = if neg && tenths > 0 { "-" } else { "+" };
    if w < 10 { out.append("  "); } else { out.push(' '); }
    out.append(str(sign, w, ".", f));
}

fn tui_fmt_meter_db(v: f64, floor_db: f64, out: u8[>..]&) {
    if v != v || v <= floor_db {
        out.clear();
        out.append("  --.-");
        return;
    }
    tui_fmt_signed1(v, out);
}

fn tui_fmt_fixed2(v: f64, out: u8[>..]&) {
    out.clear();
    let vc = if v != v { 0.0 } else { v };
    let neg = vc < 0.0;
    let mag = if neg { -vc } else { vc };
    let cents = (mag * 100.0 + 0.5) as! i64;
    let w = cents / 100;
    let f = cents % 100;
    if neg && cents > 0 { out.push('-'); }
    out.append(str(w, "."));
    if f < 10 { out.push('0'); }
    out.append(str(f));
}

// Formats `v` clamped to `[-99.99, +99.99]` as a fixed 6-byte signed 2-decimal string (`" -0.05"`, `"-10.00"`).
fn tui_fmt_signed2(v: f64, out: u8[>..]&) {
    out.clear();
    let vc = if v != v { 0.0 } else { clamp(v, -99.99, 99.99) };
    let neg = vc < 0.0;
    let mag = if neg { -vc } else { vc };
    let cents = clamp((mag * 100.0 + 0.5) as! i64, 0, 9999);
    let w = cents / 100;
    let f = cents % 100;
    let sign = if neg && cents > 0 { "-" } else { "+" };
    if w < 10 { out.push(' '); }
    out.append(str(sign, w, "."));
    if f < 10 { out.push('0'); }
    out.append(str(f));
}

// Formats an integer percentage clamped to `0..999` as a fixed 4-byte right-aligned string (`"  9%"`, `"100%"`).
fn tui_fmt_pct3(pct: i64, out: u8[>..]&) {
    out.clear();
    let p = clamp(pct, 0, 999);
    if p < 10 {
        out.append("  ");
    } else if p < 100 {
        out.push(' ');
    }
    out.append(str(p, "%"));
}

fn tui_db_norm(db: f32) -> f64 {
    return clamp((db + 60.0) / 60.0, 0.0, 1.0);
}

fn tui_track_effective_title(s: const kometa_ipc::DaemonStateSnapshot&, tag: const kometa::TrackTagInfo&) -> const u8[:] {
    if s.icy_title_len > 0 { return kometa_ipc::ipc_text(s.icy_title, s.icy_title_len); }
    if s.ext_active && s.title_len > 0 { return kometa_ipc::ipc_text(s.title, s.title_len); }
    let t_title = kometa::title_slice(tag);
    if t_title.len > 0 { return t_title; }
    return tui_track_display_name(s);
}

fn tui_track_effective_artist(s: const kometa_ipc::DaemonStateSnapshot&, tag: const kometa::TrackTagInfo&) -> const u8[:] {
    if s.ext_active && s.ext_artist_len > 0 {
        return kometa_ipc::ipc_text(s.ext_artist, s.ext_artist_len);
    }
    let t_art = kometa::artist_slice(tag);
    if t_art.len > 0 { return t_art; }
    if s.is_live { return "Live Radio Stream"; }
    return "Unknown Artist";
}

fn tui_track_effective_album_year<B>(s: const kometa_ipc::DaemonStateSnapshot&, tag: const kometa::TrackTagInfo&, out: B&) {
    out.clear();
    if s.ext_active && s.ext_album_len > 0 {
        out.append(kometa_ipc::ipc_text(s.ext_album, s.ext_album_len));
        let yr = kometa::year_slice(tag);
        if yr.len > 0 {
            out.append(" (");
            out.append(yr);
            out.push(')');
        }
        return;
    }
    let _ = cover_format_album_year(tag, out);
}

fn tui_track_effective_audio_spec<B>(s: const kometa_ipc::DaemonStateSnapshot&, tag: const kometa::TrackTagInfo&, out: B&) {
    out.clear();
    if s.ext_active && s.ext_audio_badge_len > 0 {
        out.append(kometa_ipc::ipc_text(s.ext_audio_badge, s.ext_audio_badge_len));
        return;
    }
    let fmt_s = if s.format_len > 0 { kometa_ipc::ipc_text(s.format_name, s.format_len) } else { "PCM" };
    cover_format_audio_spec(tag, fmt_s, s.sample_rate, s.channels, s.bit_depth, s.bitrate_kbps, out);
}

fn tui_format_header_title(s: const kometa_ipc::DaemonStateSnapshot&, out: u8[>..]&) {
    out.clear();
    if s.icy_title_len > 0 {
        out.append(kometa_ipc::ipc_text(s.icy_title, s.icy_title_len));
        return;
    }
    if s.ext_active && s.title_len > 0 {
        let t = kometa_ipc::ipc_text(s.title, s.title_len);
        if s.ext_artist_len > 0 {
            out.append(kometa_ipc::ipc_text(s.ext_artist, s.ext_artist_len));
            out.append(" - ");
        }
        out.append(t);
        return;
    }
    if s.uri_len > 0 {
        let uri = kometa_ipc::ipc_text(s.uri, s.uri_len);
        let tag = tui_cover_get_tag(uri);
        let t_title = kometa::title_slice(tag);
        let t_art = kometa::artist_slice(tag);
        if t_title.len > 0 {
            if t_art.len > 0 {
                out.append(t_art);
                out.append(" - ");
            }
            out.append(t_title);
            return;
        }
    }
    out.append(tui_track_display_name(s));
}

fn tui_header_track_time(m: const TuiModel&, out_time: u8[>..]&, out_fmt: u8[>..]&) {
    let s .= m.snap;
    let pos_ms = model_effective_pos_ms(m);
    let dur_ms = model_effective_dur_ms(m);
    var pos_s: u8[>..] = [];
    var dur_s: u8[>..] = [];
    tui_fmt_mmss(pos_ms, pos_s);
    tui_fmt_mmss(dur_ms, dur_s);
    out_time.clear();
    out_time.append(str(pos_s[..], "/", dur_s[..]));

    let fmt = if s.ext_active && s.ext_audio_badge_len > 0 {
        kometa_ipc::ipc_text(s.ext_audio_badge, s.ext_audio_badge_len)
    } else if s.format_len > 0 {
        kometa_ipc::ipc_text(s.format_name, s.format_len)
    } else {
        "PCM"
    };
    let conn_tag = if m.offline_mode { " [OFFLINE]" } else if !m.connected || s.reconnecting { " [RECONN]" } else { "" };
    let rec_tag = if s.recording { " [*REC]" } else if s.cued_active { " [B:CUE]" } else { "" };
    out_fmt.clear();
    if s.ext_active && s.ext_audio_badge_len > 0 {
        out_fmt.append(str(fmt, if s.is_live { " LIVE" } else { "" }, rec_tag, conn_tag));
    } else {
        out_fmt.append(str(s.sample_rate / 1000, "kHz ", fmt, if s.is_live { " LIVE" } else { "" }, rec_tag, conn_tag));
    }
}

fn tui_draw_header(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    guard area.height >= 2 && area.width >= 20 else { return; }
    loon::fill(frame, loon::Rect { area.x, area.y, area.width, 1 }, tui_surface_style());
    loon::fill(frame, loon::Rect { area.x, area.y + 1, area.width, 1 }, tui_deck_style());

    let s .= m.snap;
    let badge = if !s.playing { "STOP" } else if s.paused { "PAUSE" } else if s.crossfading { "XFADE" } else { "PLAY" };
    let badge_var = if !s.playing || s.paused {
        "pause"
    } else if s.crossfading {
        "xfade"
    } else {
        "play"
    };

    var x_cur = area.x;
    if area.width >= 72 {
        let r0 = tui_reel_glyph(m.reel_phase);
        let r1 = tui_reel_glyph(m.reel_phase + 4.0);
        let reel_st = if s.playing && !s.paused { g_ui_styles.surface_warn } else { g_ui_styles.surface_dim };
        loon::text(frame, area, x_cur, area.y, str("(", r0, ")=(", r1, ") "), reel_st);
        x_cur += 8;
    }
    let bw = ui_badge(frame, loon::Rect { x_cur, area.y, max(0, area.width - (x_cur - area.x)), 1 }, badge, badge_var);
    x_cur += bw + 1;

    var time_s: u8[>..] = [];
    var fmt_s:  u8[>..] = [];
    tui_header_track_time(m, time_s, fmt_s);
    let right_full = str(" ", time_s[..], "  ", fmt_s[..], " ");
    let right_min = str(" ", time_s[..], " ");
    let use_full_right = area.width >= (x_cur - area.x) + (right_full.len as i32) + 28;
    let right_txt = if use_full_right { right_full[..] } else { right_min[..] };
    let right_w = min(max(0, area.width - (x_cur - area.x) - 8), right_txt.len as i32);
    if right_w > 0 {
        let rx = area.x + area.width - right_w;
        loon::text(frame, loon::Rect { rx, area.y, right_w, 1 }, rx, area.y, right_txt[..right_w], g_ui_styles.surface_dim);
    }

    let mid_w = max(0, area.width - (x_cur - area.x) - right_w - 1);
    var title_full: u8[>..] = [];
    tui_format_header_title(s, title_full);
    let title_cols = tui_utf8_display_width(title_full[..]) as i32;
    let want_gauge = mid_w >= 26;
    let max_title_w = if want_gauge { clamp((mid_w * 48) / 100, 14, 44) } else { mid_w };
    let title_w = clamp(min(title_cols, max_title_w), 0, mid_w);
    if title_w > 0 {
        var title_shown: u8[..512] = [];
        tui_marquee_window(title_full[..], title_w, m.ui_tick, m.title_marquee_gen, title_shown);
        loon::text(frame, loon::Rect { x_cur, area.y, title_w, 1 }, x_cur, area.y, title_shown[..], g_ui_styles.surface_warn);
        x_cur += title_w + 1;
    }

    let pos_ms = model_effective_pos_ms(m);
    let dur_ms = model_effective_dur_ms(m);
    let avail_g = area.x + area.width - right_w - 1 - x_cur;
    if want_gauge && avail_g >= 10 {
        let frac = if s.is_live {
            if s.playing { 1.0 } else { 0.0 }
        } else if dur_ms > 0 {
            clamp((pos_ms * 1.0) / (dur_ms * 1.0), 0.0, 1.0)
        } else {
            0.0
        };
        var prog_s: u8[>..] = [];
        if s.is_live {
            prog_s.append("LIVE");
        } else {
            tui_fmt_pct3((clamp(frac, 0.0, 1.0) * 100.0 + 0.5) as! i64, prog_s);
        }
        let g_rect = loon::Rect { x_cur, area.y, avail_g, 1 };
        m.seek_rect = g_rect;
        let can_seek = !s.ext_active || (s.ext_actions_mask & kometa_ipc::PLUGIN_ACT_SEEK) != 0;
        let _ = g_ui_hits.add(g_rect, "hdr_seek", UiHitRole.Slider, 0, 0, can_seek);
        loon::line_gauge(frame, g_rect, frac, loon::LineGauge {
            style:    tui_surface_style(),
            filled:   g_ui_styles.surface_accent,
            unfilled: g_ui_styles.surface_dim,
            label:    prog_s[..],
            ..
        });
    }

    // Row 1: non-interactive hairline buffer between timeline (`y=0`) and clickable tabs (`y=2`)
    var rule: u8[>..] = [];
    let rule_n = min(area.width as i64, 240);
    for _ in rule_n { rule.append("─"); }
    loon::text(frame, loon::Rect { area.x, area.y + 1, area.width, 1 }, area.x, area.y + 1, rule[..], tui_border_idle_style());
}

fn tui_draw_tabs(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let labels:  const u8[:][3] = ["[ EQ APO ]", "[ Visualizer ]", "[ Queue & Sources ]"];
    let tab_ids: const u8[:][3] = ["tab_eq", "tab_vis", "tab_queue"];
    let active_idx: i64 = match m.screen {
        EqAnalysis => 0,
        Visualizer => 1,
        QueueSources => 2,
    };

    var right_edge = area.x + area.width;
    if area.width >= 72 {
        let tape_lbl = if m.zen_cassette { "[z] Exit Tape" } else { "[z] Tape" };
        let help_lbl = "[?] Help";
        let help_w = help_lbl.len as i32;
        let tape_w = tape_lbl.len as i32;
        let hx = area.x + area.width - help_w - 1;
        let tx = hx - tape_w - 2;
        if tx > area.x + 24 {
            m.help_btn_rect = ui_draw_interactive_chip(
                frame, loon::Rect { hx, area.y, help_w, 1 }, "tab_help", help_lbl,
                UiHitRole.Pill, g_ui_hits, m.show_help, false, false, "dim", 0, 0,
            );
            m.tape_btn_rect = ui_draw_interactive_chip(
                frame, loon::Rect { tx, area.y, tape_w, 1 }, "tab_tape", tape_lbl,
                UiHitRole.Pill, g_ui_hits, m.zen_cassette, false, false, "accent", 0, 0,
            );
            right_edge = tx - 1;

            if area.width >= 90 {
                let src_lbl = "[P] Sources";
                let src_w = src_lbl.len as i32;
                let sx = right_edge - src_w - 1;
                if sx > area.x + 56 {
                    let src_var = if m.snap.ext_active { "ok" } else { "accent" };
                    m.tab_sources_rect = ui_draw_interactive_chip(
                        frame, loon::Rect { sx, area.y, src_w, 1 }, "tab_sources", src_lbl,
                        UiHitRole.Pill, g_ui_hits, m.show_sources_drawer, false, false, src_var, 0, 0,
                    );
                    right_edge = sx;
                }
            }
            if area.width >= 82 {
                let foc_lbl = "[f] Focus";
                let foc_w = foc_lbl.len as i32;
                let fx = right_edge - foc_w - 1;
                if fx > area.x + 48 {
                    m.tab_focus_rect = ui_draw_interactive_chip(
                        frame, loon::Rect { fx, area.y, foc_w, 1 }, "tab_focus", foc_lbl,
                        UiHitRole.Pill, g_ui_hits, m.show_focus, false, false, "accent", 0, 0,
                    );
                    right_edge = fx;
                }
            }
            right_edge -= 1;
        }
    }

    var x = area.x + (if area.width >= 64 { 1 } else { 0 });
    for i in 3 {
        let lbl = labels[i];
        let lw = lbl.len as i32;
        if x >= right_edge { break; }
        let draw_w = min(lw, right_edge - x);
        guard draw_w >= 4 else { break; }
        let is_act = i == active_idx && !m.zen_cassette && !m.show_help && !m.show_focus && !m.show_sources_drawer;
        m.tab_rects[i] = ui_draw_interactive_chip(
            frame, loon::Rect { x, area.y, draw_w, 1 }, tab_ids[i], lbl,
            UiHitRole.Pill, g_ui_hits, is_act, false, false, "dim", 0, i as! i32,
        );
        x += draw_w + 2;
    }
}

fn tui_draw_vu_col_on(
    surf:    loon::Surface&,
    px_x0:   i32,
    px_w:    i32,
    ph:      i32,
    rms_db:  f32,
    pk_db:   f32,
    hold_db: f32,
    is_clip: bool,
    pal:     const VisPalette&,
    chrome:  const ChromeTheme&,
) {
    let rms_h = (tui_db_norm(rms_db) * max(1, ph - 1) + 0.5) as! i32;
    let pk_h = (tui_db_norm(pk_db) * max(1, ph - 1) + 0.5) as! i32;
    let hold_py = clamp(ph - 1 - ((tui_db_norm(hold_db) * max(1, ph - 1) + 0.5) as! i32), 0, ph - 1);
    for dy in ph {
        let py = ph - 1 - dy;
        let norm_y = (dy * 1.0) / max(1, ph - 1);
        let full_c = tui_theme_sample(pal, norm_y, pal.color_mode);
        let dim_c = loon::Pixel {
            red:   (full_c.red / 2),
            green: (full_c.green / 2),
            blue:  (full_c.blue / 2),
            alpha: 255,
        };
        for dx in px_w {
            if dy < rms_h {
                loon::surface_set(surf, px_x0 + dx, py, full_c);
            } else if dy < pk_h {
                loon::surface_set(surf, px_x0 + dx, py, dim_c);
            } else if dy == 0 {
                loon::surface_set(surf, px_x0 + dx, py, loon::pixel(chrome.border_idle));
            }
        }
    }
    if hold_db > -59.5 {
        for dx in px_w {
            loon::surface_set(surf, px_x0 + dx, hold_py, loon::pixel(pal.peak_rgb));
        }
    }
    if is_clip {
        for dx in px_w {
            loon::surface_set(surf, px_x0 + dx, 0, loon::pixel(chrome.clip_bg));
        }
    }
}

fn tui_draw_analog_vu(frame: loon::Frame&, rect: loon::Rect, v: const kometa_ipc::DaemonVisPacket&, cl: bool, cr: bool) {
    guard rect.width >= 10 && rect.height >= 4 else { return; }
    let dial_h = max(3, rect.height - 1);
    let dial_rect = loon::Rect { rect.x, rect.y, rect.width, dial_h };
    let bounds = loon::PlotBounds { x_min: -1.12, x_max: 1.12, y_min: -0.08, y_max: 1.06 };
    guard loon::canvas_begin(g_vu_canvas, dial_rect.width, dial_rect.height, bounds, loon::Marker.Braille) else { return; }

    let r_arc: f64 = 0.88;
    let span:  f64 = 0.94;
    let arc_cream = g_ui_styles.warn;
    let arc_red = loon::Style { fg: g_ui_styles.clip.bg, bg: g_ui_styles.deck.bg, bold: true, .. };
    for i in 24 {
        let t0 = (i * 1.0) / 24.0;
        let t1 = ((i + 1) * 1.0) / 24.0;
        let a0 = -span + t0 * (2.0 * span);
        let a1 = -span + t1 * (2.0 * span);
        let st = if t0 >= 0.72 { arc_red } else { arc_cream };
        loon::canvas_line(g_vu_canvas, loon::PlotPoint { r_arc * kometa_dsp::dsp_sin(a0), r_arc * kometa_dsp::dsp_cos(a0) },
            loon::PlotPoint { r_arc * kometa_dsp::dsp_sin(a1), r_arc * kometa_dsp::dsp_cos(a1) }, st);
    }
    let ticks: f64[5] = [0.0, 0.35, 0.65, 0.78, 1.0];
    for t in ticks {
        let ang = -span + t * (2.0 * span);
        let sx = kometa_dsp::dsp_sin(ang);
        let cy = kometa_dsp::dsp_cos(ang);
        loon::canvas_line(g_vu_canvas, loon::PlotPoint { 0.76 * sx, 0.76 * cy }, loon::PlotPoint { 0.96 * sx, 0.96 * cy },
            if t >= 0.75 { arc_red } else { arc_cream });
    }

    let nl = clamp(tui_db_norm(v.l_peak_db), 0.0, 1.0);
    let nr = clamp(tui_db_norm(v.r_peak_db), 0.0, 1.0);
    let al = -span + nl * (2.0 * span);
    let ar = -span + nr * (2.0 * span);
    loon::canvas_line(g_vu_canvas, loon::PlotPoint { -0.05, 0.0 }, loon::PlotPoint { 0.84 * kometa_dsp::dsp_sin(al), 0.84 * kometa_dsp::dsp_cos(al) },
        if cl { tui_clip_style() } else { tui_accent_style() });
    loon::canvas_line(g_vu_canvas, loon::PlotPoint { 0.05, 0.0 }, loon::PlotPoint { 0.76 * kometa_dsp::dsp_sin(ar), 0.76 * kometa_dsp::dsp_cos(ar) },
        if cr { tui_magenta_style() } else { tui_amber_style() });
    loon::render_canvas(frame, dial_rect, g_vu_canvas);
    loon::text(frame, rect, rect.x, rect.y + dial_h, "-60  -12  -3  0", tui_dim_style());
}

fn tui_draw_meter_rail(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    m.meter_mode_rect = loon::Rect { area.x + 1, area.y, max(0, area.width - 1), 1 };
    let hdr = if m.vu_analog { " Meters [VU] " } else { " Meters [Bars] " };
    let box = loon::panel(frame, area, hdr, tui_border_idle_style());
    guard box.height >= 6 && box.width >= 14 else { return; }
    let v .= m.vis;
    var l_s:  u8[>..] = [];
    var r_s:  u8[>..] = [];
    var hl_s: u8[>..] = [];
    var hr_s: u8[>..] = [];
    var lu_s: u8[>..] = [];
    var cr_s: u8[>..] = [];
    tui_fmt_meter_db(v.l_peak_db, -99.5, l_s);
    tui_fmt_meter_db(v.r_peak_db, -99.5, r_s);
    tui_fmt_meter_db(v.l_hold_db, -99.5, hl_s);
    tui_fmt_meter_db(v.r_hold_db, -99.5, hr_s);
    tui_fmt_meter_db(v.lufs_s_db, -69.5, lu_s);
    tui_fmt_signed2(v.correlation, cr_s);

    let cl = v.clip_l || m.clip_hold_l > 0;
    let cr = v.clip_r || m.clip_hold_r > 0;
    let cur_cl = v.clip_l || v.l_peak_db >= -0.05;
    let cur_cr = v.clip_r || v.r_peak_db >= -0.05;
    var y = box.y;
    if m.vu_analog && box.height >= 14 {
        let dial_h = clamp(box.height - 7, 6, 10);
        tui_draw_analog_vu(frame, loon::Rect { box.x, box.y, box.width, dial_h }, v, cl, cr);
        y = box.y + dial_h;
        loon::text(frame, box, box.x, y, str("L ", l_s[..]), if cur_cl { tui_clip_style() } else { tui_accent_style() });
        loon::text(frame, box, box.x + 10, y, str("R ", r_s[..]), if cur_cr { tui_clip_style() } else { tui_amber_style() });
        y += 1;
        loon::text(frame, box, box.x, y, str("Hold:", hl_s[..], "/", hr_s[..]), if cl || cr { tui_clip_style() } else { tui_cream_style() });
        y += 1;
    } else {
        let vu_rows = clamp(box.height - 6, 4, 14);
        let vu_rect = loon::Rect { box.x + 1, box.y + 1, 5, vu_rows };
        let sw, sh = loon::surface_size_for(vu_rect, loon::SurfaceMode.HalfBlock);
        if loon::surface_begin(g_vu_surface, sw, sh) {
            loon::surface_clear(g_vu_surface, tui_theme_surface_bg(g_ui_theme.chrome));
            tui_draw_vu_col_on(g_vu_surface, 0, 2, sh, v.l_rms_db, v.l_peak_db, v.l_hold_db, cl, g_ui_theme.palette, g_ui_theme.chrome);
            tui_draw_vu_col_on(g_vu_surface, 3, 2, sh, v.r_rms_db, v.r_peak_db, v.r_hold_db, cr, g_ui_theme.palette, g_ui_theme.chrome);
            loon::render_surface(frame, vu_rect, g_vu_surface, loon::SurfaceMode.HalfBlock);
        }

        loon::text(frame, box, box.x, box.y, " L  R", tui_dim_style());
        let scale_x = box.x + 7;
        let val_x = box.x + 11;
        loon::text(frame, box, val_x, box.y, if cl || cr { "!CLIP!" } else { "dBFS" }, if cl || cr { tui_clip_style() } else { tui_dim_style() });

        // Align ruler ticks directly with bar rows (`box.y + 1` = 0 dB .. `box.y + vu_rows` = -60 dB).
        loon::text(frame, box, scale_x, box.y + 1, "0  ", tui_dim_style());
        if vu_rows >= 9 {
            loon::text(frame, box, scale_x, box.y + 1 + vu_rows / 3, "-20", tui_dim_style());
            loon::text(frame, box, scale_x, box.y + 1 + (2 * vu_rows) / 3, "-40", tui_dim_style());
        }
        loon::text(frame, box, scale_x, box.y + vu_rows, "-60", tui_dim_style());

        loon::text(frame, box, val_x, box.y + 1, str("L ", l_s[..]), if cur_cl { tui_clip_style() } else { tui_accent_style() });
        if vu_rows >= 2 {
            loon::text(frame, box, val_x, box.y + 2, str("R ", r_s[..]), if cur_cr { tui_clip_style() } else { tui_accent_style() });
        }
        if vu_rows >= 5 {
            loon::text(frame, box, val_x, box.y + 4, "Hold", tui_dim_style());
            loon::text(frame, box, val_x, box.y + 5, str("L ", hl_s[..]), if cl { tui_clip_style() } else { tui_cream_style() });
        }
        if vu_rows >= 7 {
            loon::text(frame, box, val_x, box.y + 6, str("R ", hr_s[..]), if cr { tui_clip_style() } else { tui_cream_style() });
        }
        y = box.y + 1 + vu_rows;
    }

    if y < box.y + box.height {
        loon::text(frame, box, box.x, y, str("LUFS-S ", lu_s[..], " dB"), tui_cream_style());
        y += 1;
    }
    if y < box.y + box.height {
        loon::text(frame, box, box.x, y, str("Corr   ", cr_s[..]), if v.correlation < 0.0 { tui_amber_style() } else { tui_accent_style() });
        y += 1;
    }
    if y < box.y + box.height {
        let bar_w = max(7, box.width - 6);
        let mid = bar_w / 2;
        let c_pos = clamp(((clamp(v.correlation, -1.0, 1.0) + 1.0) * 0.5 * (bar_w - 1) + 0.5) as! i32, 0, bar_w - 1);
        loon::text(frame, box, box.x, y, "-1", tui_dim_style());
        for cx in bar_w {
            let in_seg = (cx >= min(mid, c_pos) && cx <= max(mid, c_pos));
            let ch = if cx == c_pos { "◆" } else if cx == mid { "┼" } else if in_seg { "━" } else { "─" };
            let cst = if !in_seg && cx != mid {
                tui_dim_style()
            } else if v.correlation < -0.05 {
                tui_magenta_style()
            } else {
                tui_accent_style()
            };
            loon::text(frame, box, box.x + 3 + cx, y, ch, cst);
        }
        loon::text(frame, box, box.x + 4 + bar_w, y, "+1", tui_dim_style());
        y += 1;
    }
    if y < box.y + box.height {
        let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
        loon::text(frame, box, box.x, y, str("Tap:", tap, " [v]"), tui_dim_style());
        y += 1;
    }
    if y < box.y + box.height {
        let lim_act = m.snap.limiter_enabled && (v.lim_active || m.lim_hold > 0);
        let norm_s = if m.snap.lufs_norm { "NORM:ON " } else { "NORM:OFF" };
        loon::text(frame, box, box.x, y, norm_s, tui_dim_style());
        let lim_s = if !m.snap.limiter_enabled {
            " LIM:--"
        } else if lim_act {
            " LIM:ACT"
        } else {
            " LIM:ON"
        };
        loon::text(frame, box, box.x + 8, y, lim_s, if lim_act { tui_amber_style() } else { tui_dim_style() });
    }
}

fn tui_draw_welcome_overlay(frame: loon::Frame&, area: loon::Rect, _m: const TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let rows: const u8[:][8] = [
        "EXIT & BACKGROUND PLAYBACK:",
        "  q        Close TUI window only (music keeps playing in background)",
        "  Ctrl+Q   Stop playback and shut down background daemon completely",
        "CONTROLS:",
        "  1-4 Tab  1 EQ APO | 2 Visualizer | 3 Queue & Files | 4/F Focus",
        "  Drop     Drag & drop audio files or URLs anywhere to play immediately",
        "  Space    Play/Pause | -/= Vol | P Sources & Audio | z Tape | ? Keymap",
        "Press Enter, Esc, or click anywhere to start...",
    ];
    let want_h = min(area.height, (rows.len as i32) + 2);
    let want_w = min(area.width, 76);
    let lay = ui_modal(frame, area, " KOMETA MK-II — Quick Guide ", want_w, want_h, g_ui_hits, "", "welcome_close");
    let box = lay.inner;
    guard box.height >= 2 && box.width >= 20 else { return; }
    let hdr_st = g_ui_styles.surface_accent;
    let foot_st = g_ui_styles.surface_ok;
    for i in min(rows.len, box.height) {
        let st = if i == 0 || i == 3 {
            hdr_st
        } else if i == rows.len - 1 {
            foot_st
        } else {
            tui_surface_style()
        };
        loon::text(frame, box, box.x + 1, box.y + (i as i32), rows[i], st);
    }
}

fn tui_draw_help_overlay(frame: loon::Frame&, area: loon::Rect, _m: const TuiModel&) {
    let rows: const u8[:][18] = [
        "GLOBAL:   1-4 Tab/Focus | Space Play/Pause | -/= Vol | </> Rate | n/N Next/Prev",
        "          4/F Focus | P Sources & Audio | z Tape | v EQ Tap | V Bars/VU | T Themes",
        "          q Close TUI (bg) | Ctrl+Q Stop daemon | ? Help",
        "EQ APO:   m Mode (Param/G10/G15/G31) | b Bypass | a AutoPreamp | u/U Preamp | R Flat",
        "          p Presets | A Import APO | E Export APO | h Phase Curve",
        "          Graphic: Left/Right Band, Up/Down Gain | Param: k/j Gain, Left/Right Freq",
        "          Param: [/] Q | f Filter Type | C Stereo Ch | Press 'i'/'+' Add | e On | x Del",
        "VISUALS:  Left/Right Seek +/-5s | e EQ Overlay | w Picker | t Cycle Theme | T Themes",
        "          p/P Preset | |/_ Split | x Close | m Widget | s Swap | S Style | Z Zoom | f Solo",
        "          Tab/Alt+Arrows Focus | [/]/Alt+Shift+Arrows Resize | 0 Reset | M Rail | v/V VU",
        "          (/) PgUp/PgDn Plugin/Milk",
        "QUEUE:    Tab Switch Pane | Up/Down Select | Enter Open/Jump | a Enqueue | B Cue B",
        "          c/+ New Playlist | s Save | J/K Reorder | x Del | X Clear | r Repeat | s Shuf",
        "DSP/GEN:  w WSOLA Pitch | c XF Curve | {/} XF ms | l Norm | k Limiter | t Trim",
        "          g Signal Gen On/Off | G Wave (Sine / Sweep / White / Pink)",
        "REC/DVR:  o Live WAV Rec | O Save 15s DVR Clip | B Cue Deck B | W Swap Decks A<->B",
        "DROP:     Drag & Drop files/URLs anywhere -> Open 1st & Enqueue rest (or pass CLI args)",
        "MOUSE:    Click Panes/Tabs/Covers/Meters | Drag Split Dividers | DblClick Edit | Scroll",
    ];
    let want_h = min(area.height, (rows.len as i32) + 2);
    let want_w = min(area.width, 94);
    let lay = ui_modal(frame, area, " KOMETA MK-II Keymap (? / Esc Close) ", want_w, want_h, g_ui_hits, "", "help_close");
    let box = lay.inner;
    guard box.height >= 2 && box.width >= 20 else { return; }
    let hdr_st = g_ui_styles.surface_accent;
    for i in min(rows.len, box.height) {
        let row = rows[i];
        let y = box.y + (i as i32);
        let is_hdr = i == 0 || i == 3 || i == 7 || i == 11 || i == 13 || i == 15 || i == 16 || i == 17;
        if is_hdr && row.len > 10 {
            loon::text(frame, box, box.x + 1, y, row[..10], hdr_st);
            loon::text(frame, box, box.x + 11, y, row[10..], tui_surface_style());
        } else {
            loon::text(frame, box, box.x + 1, y, row, tui_surface_style());
        }
    }
}

fn tui_draw_footer(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_surface_style());
    let s .= m.snap;
    var rate_s: u8[>..] = [];
    var vol_s:  u8[>..] = [];
    tui_fmt_fixed2(s.playback_rate, rate_s);
    let vol_raw = if s.volume != s.volume { 0.0 } else { clamp(s.volume, 0.0, 9.99) };
    tui_fmt_pct3((vol_raw * 100.0 + 0.5) as! i64, vol_s);
    let pitch_tag = if !s.pitch_preserve {
        " VAR"
    } else if rate_s[..] != "1.00" {
        " WSOLA"
    } else {
        ""
    };
    let vol_txt = if vol_s[0] == ' ' { str("Vol:", vol_s[..]) } else { str("Vol: ", vol_s[..]) };
    let rate_txt = str(rate_s[..], "x", pitch_tag);
    let eq_txt = if s.eq_bypass { "EQ:BYP" } else { "EQ:ON" };

    // Clean right-aligned transport metrics: `Vol: 66%  1.00x  EQ:ON`
    var left_w = area.width;
    let need_r = (vol_txt.len as i32) + 2 + (rate_txt.len as i32) + 2 + (eq_txt.len as i32) + 1;
    if area.width >= need_r + 12 {
        let eq_w = eq_txt.len as i32;
        let rt_w = rate_txt.len as i32;
        let vl_w = vol_txt.len as i32;
        let ex = area.x + area.width - eq_w - 1;
        let rx = ex - rt_w - 2;
        let vx = rx - vl_w - 2;
        m.eq_footer_rect = loon::Rect { ex, area.y, eq_w, 1 };
        m.rate_rect = loon::Rect { rx, area.y, rt_w, 1 };
        m.vol_rect = loon::Rect { vx, area.y, vl_w, 1 };
        let eq_st = if s.eq_bypass { g_ui_styles.badge_xfade } else { g_ui_styles.surface_ok };
        loon::text(frame, m.vol_rect, vx, area.y, vol_txt[..], g_ui_styles.surface_accent);
        loon::text(frame, m.rate_rect, rx, area.y, rate_txt[..], tui_surface_style());
        loon::text(frame, m.eq_footer_rect, ex, area.y, eq_txt, eq_st);
        left_w = max(0, vx - area.x - 2);
    }

    let hints = if m.show_help {
        "Esc / ? Close"
    } else if m.show_sources_drawer {
        "Tab Switch Pane/Field | Up/Down Select | Left/Right Adjust | Enter Action | Esc Close"
    } else if m.pl_modal_open || m.pl_creating {
        "Enter Confirm | Tab Toggle Mode | Esc Cancel"
    } else if m.show_vis_picker {
        "Tab Switch Tab | Up/Down/j/k Move | Enter Apply | Esc Close"
    } else if m.show_welcome {
        "Enter / Esc Start"
    } else if m.show_focus {
        "Space Play/Pause | Left/Right Seek | -/= Vol | n/N Track | P Sources | Esc/f Back"
    } else if m.zen_cassette {
        "←/→ Seek | </> Rate | v Tap | t/T Theme | 4/F Focus | ? Help"
    } else {
        match m.screen {
            EqAnalysis => if m.num_edit != NumEditTarget.None {
                "Enter Apply | Tab Next | Esc Cancel | 0-9 . - k"
            } else if m.snap.eq_mode == 0 {
                "i/+ Add | f Type | C Ch | [/] Q | k/j Gain | p Presets | b Bypass | ? Help"
            } else {
                "a AutoPre | p Presets | Drag/Wheel Fader | Enter Edit | ? Help"
            },
            Visualizer => "e EQ-ovr | w Pick | t/T Theme | p/m/f Layout | 4/F Focus | ? Help",
            QueueSources => match m.q_focus {
                Playlists => "c/+ New | s Save | Enter Load | x Del | Tab Pane | ? Help",
                FileBrowser, BrowserPath => "Enter Open | a Queue | B Cue B | f Filter | d Drives | ? Help",
                _ => "Enter Play | a Queue | c NewPl | D DSP Tools | P Sources | ? Help",
            },
        }
    };
    let err_txt = if m.snap.last_error_len > 0 { kometa_ipc::ipc_text(m.snap.last_error, m.snap.last_error_len) } else { "" };
    let status = if m.status_len > 0 { kometa_ipc::ipc_text(m.status_msg, m.status_len) } else { err_txt };
    let status_st = if m.status_len == 0 && err_txt.len > 0 {
        if m.snap.reconnecting { g_ui_styles.surface_warn } else { tui_clip_style() }
    } else {
        g_ui_styles.surface_accent
    };
    if status.len > 0 && left_w > 24 {
        let sw = min(left_w / 3, status.len as i32);
        let hw = max(0, left_w - sw - 2);
        loon::text(frame, loon::Rect { area.x, area.y, hw, 1 }, area.x, area.y, hints, g_ui_styles.surface_dim);
        loon::text(frame, loon::Rect { area.x + left_w - sw, area.y, sw, 1 }, area.x + left_w - sw, area.y, status, status_st);
    } else if left_w > 0 {
        loon::text(frame, loon::Rect { area.x, area.y, left_w, 1 }, area.x, area.y, hints, g_ui_styles.surface_dim);
    }
}
