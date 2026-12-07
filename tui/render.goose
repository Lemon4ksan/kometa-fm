// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Shared Loon color palette, single-thread widget owners, top transport bar, tabs,
// persistent right-hand stereo/LUFS meter rail (when width >= 90), and footer hints.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa_dsp from "..";
import kometa_ipc from "../ipc";

// Single UI-thread Loon widget owners (`root struct`s kept out of `TuiModel` and `tui_ws_worker`).
var g_eq_canvas:    loon::Canvas     = loon::Canvas { .. };
var g_vis_surface:  loon::Surface    = loon::Surface { .. };
var g_vu_surface:   loon::Surface    = loon::Surface { .. };
var g_vu_canvas:    loon::Canvas     = loon::Canvas { .. };
var g_scope_canvas: loon::Canvas     = loon::Canvas { .. };
var g_gonio_canvas: loon::Canvas     = loon::Canvas { .. };
var g_picker:       loon::FilePicker = loon::FilePicker { .. };
var g_url_editor:   loon::Editor     = loon::Editor { .. };
var g_apo_editor:   loon::Editor     = loon::Editor { .. };
var g_num_editor:   loon::Editor     = loon::Editor { .. };
var g_picker_ready: bool             = false;

fn tui_open_cwd_picker() -> bool {
    var cwd: u8[>..] = [];
    if kometa_ipc::proc_cwd(cwd) && cwd.len > 0 {
        if loon::picker_open(g_picker, cwd[..]) { return true; }
    }
    return loon::picker_open(g_picker, ".");
}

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
    g_apo_editor.value.clear();
    g_apo_editor.caret = 0;
    g_num_editor.value.clear();
    g_num_editor.caret = 0;
    g_picker_ready = tui_open_cwd_picker();
}

fn tui_draw_num_editor(frame: loon::Frame&, rect: loon::Rect, m: const TuiModel&) {
    let st = if m.num_pristine {
        loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0xFDE68A), bold: true, .. }
    } else {
        loon::Style { fg: loon::rgb(0xFFFFFF), bg: loon::rgb(0x1E293B), bold: true, .. }
    };
    loon::editor_draw(frame, rect, g_num_editor, loon::EditorOptions {
        multiline: false,
        focused:   true,
        style:     st,
        ..
    });
}

const TUI_BG_DECK:    u32 = 0x0E111A;
const TUI_BG_SURFACE: u32 = 0x161B28;

fn tui_deck_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xEAE6DF), bg: loon::rgb(TUI_BG_DECK), .. };
}

fn tui_surface_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xEAE6DF), bg: loon::rgb(TUI_BG_SURFACE), .. };
}

fn tui_bar_fg(hex: u32, is_bold: bool = false) -> loon::Style {
    return loon::Style { fg: loon::rgb(hex), bg: loon::rgb(TUI_BG_SURFACE), bold: is_bold, .. };
}

fn tui_cream_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xFDE68A), bg: loon::rgb(TUI_BG_DECK), bold: true, .. };
}

fn tui_amber_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xFB923C), bg: loon::rgb(TUI_BG_DECK), bold: true, .. };
}

fn tui_magenta_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xF472B6), bg: loon::rgb(TUI_BG_DECK), bold: true, .. };
}

fn tui_accent_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0x22D3EE), bg: loon::rgb(TUI_BG_DECK), bold: true, .. };
}

fn tui_ok_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xA3E635), bg: loon::rgb(TUI_BG_DECK), bold: true, .. };
}

fn tui_warn_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xFDE68A), bg: loon::rgb(TUI_BG_DECK), bold: true, .. };
}

fn tui_clip_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xFFFFFF), bg: loon::rgb(0xE11D48), bold: true, .. };
}

fn tui_dim_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0x64748B), bg: loon::rgb(TUI_BG_DECK), .. };
}

fn tui_reel_glyph(phase: f64) -> const u8[:] {
    let frames: const u8[:][8] = ["⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"];
    let idx = ((phase as! i64) % 8 + 8) % 8;
    return frames[idx];
}

fn tui_lerp_pixel(c0: u32, c1: u32, t: f64) -> loon::Pixel {
    let u = clamp(t, 0.0, 1.0);
    let r0 = ((c0 >> 16) & 255) as f64;
    let g0 = ((c0 >> 8) & 255) as f64;
    let b0 = (c0 & 255) as f64;
    let r1 = ((c1 >> 16) & 255) as f64;
    let g1 = ((c1 >> 8) & 255) as f64;
    let b1 = (c1 & 255) as f64;
    let r = (r0 + (r1 - r0) * u + 0.5) as! u8;
    let g = (g0 + (g1 - g0) * u + 0.5) as! u8;
    let b = (b0 + (b1 - b0) * u + 0.5) as! u8;
    return loon::Pixel { r, g, b, 255 };
}

fn tui_rave_gradient_pixel(norm_y: f64) -> loon::Pixel {
    let y = clamp(norm_y, 0.0, 1.0);
    if y < 0.35 {
        return tui_lerp_pixel(0x22D3EE, 0xA3E635, y / 0.35);
    }
    if y < 0.72 {
        return tui_lerp_pixel(0xA3E635, 0xFDE68A, (y - 0.35) / 0.37);
    }
    if y < 0.88 {
        return tui_lerp_pixel(0xFDE68A, 0xFB923C, (y - 0.72) / 0.16);
    }
    return tui_lerp_pixel(0xFB923C, 0xF472B6, (y - 0.88) / 0.12);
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

fn tui_header_right_ctl(m: const TuiModel&, out: u8[>..]&) {
    out.clear();
    let s .= m.snap;
    let pos_ms = if s.playing && m.vis.seq > 0 { m.vis.position_ms } else { s.position_ms };
    var pos_s:  u8[>..] = [];
    var dur_s:  u8[>..] = [];
    var rate_s: u8[>..] = [];
    var vol_s:  u8[>..] = [];
    tui_fmt_mmss(pos_ms, pos_s);
    tui_fmt_mmss(s.duration_ms, dur_s);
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
    out.append(str(" ", pos_s[..], "/", dur_s[..], "  Vol:", vol_s[..], "  ", rate_s[..], "x", pitch_tag,
        if s.eq_bypass { "  EQ:BYP" } else { "  EQ:ON" }));
}

fn tui_header_gauge_width(m: const TuiModel&, area_w: i32, out_ctl: u8[>..]&) -> i32, i32 {
    tui_header_right_ctl(m, out_ctl);
    let rc_w = min(area_w, out_ctl.len as i32);
    let g_w = max(0, area_w - rc_w - 1);
    return g_w, rc_w;
}

fn tui_draw_header(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    guard area.height >= 2 && area.width >= 20 else { return; }
    loon::fill(frame, area, tui_surface_style());
    let s .= m.snap;
    let badge = if !s.playing { "STOP" } else if s.paused { "PAUSE" } else if s.crossfading { "XFADE" } else { "PLAY" };
    let badge_style = if !s.playing || s.paused {
        loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0xFDE68A), bold: true, .. }
    } else if s.crossfading {
        loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0xF472B6), bold: true, .. }
    } else {
        loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0xA3E635), bold: true, .. }
    };

    let title = tui_track_display_name(s);
    let fmt = if s.format_len > 0 { kometa_ipc::ipc_text(s.format_name, s.format_len) } else { "PCM" };
    let conn_tag = if m.offline_mode { " [OFFLINE]" } else if !m.connected || s.reconnecting { " [RECONN]" } else { "" };
    let rec_tag = if s.recording { " [*REC]" } else if s.cued_active { " [B:CUE]" } else { "" };

    var x_cur = area.x;
    if area.width >= 52 {
        let r0 = tui_reel_glyph(m.reel_phase);
        let r1 = tui_reel_glyph(m.reel_phase + 4.0);
        let reel_st = if s.playing && !s.paused { tui_bar_fg(0xFB923C, true) } else { tui_bar_fg(0x64748B) };
        loon::text(frame, area, x_cur, area.y, str("(", r0, ")=(", r1, ") "), reel_st);
        x_cur += 8;
    }
    loon::text(frame, area, x_cur, area.y, str(" ", badge, " "), badge_style);
    let title_x = x_cur + (badge.len as i32) + 3;
    let info_right = str(" ", s.sample_rate / 1000, "kHz ", fmt, if s.is_live { " LIVE" } else { "" }, rec_tag, conn_tag);
    let info_w = min(area.width, info_right.len as i32);
    let show_info = area.width > info_w + (title_x - area.x) + 6;
    if show_info {
        loon::text(frame, area, area.x + area.width - info_w, area.y, info_right[..], tui_bar_fg(0x94A3B8));
    }
    let right_pad = if show_info { info_w + 1 } else { 0 };
    let avail_t = max(4, area.width - (title_x - area.x) - right_pad);
    let t_clip = loon::Rect { title_x, area.y, avail_t, 1 };
    loon::text(frame, t_clip, title_x, area.y, title, tui_bar_fg(0xFDE68A, true));

    // Row 2: progress LineGauge + volume + speed
    let pos_ms = if s.playing && m.vis.seq > 0 { m.vis.position_ms } else { s.position_ms };
    var right_ctl: u8[>..] = [];
    let g_w, rc_w = tui_header_gauge_width(m, area.width, right_ctl);
    if g_w >= 8 {
        let frac = if s.is_live {
            if s.playing { 1.0 } else { 0.0 }
        } else if s.duration_ms > 0 {
            clamp((pos_ms * 1.0) / (s.duration_ms * 1.0), 0.0, 1.0)
        } else {
            0.0
        };
        var prog_s: u8[>..] = [];
        if s.is_live {
            prog_s.append("LIVE");
        } else {
            tui_fmt_pct3((clamp(frac, 0.0, 1.0) * 100.0 + 0.5) as! i64, prog_s);
        }
        loon::line_gauge(frame, loon::Rect { area.x, area.y + 1, g_w, 1 }, frac, loon::LineGauge {
            style:    tui_surface_style(),
            filled:   tui_bar_fg(0x22D3EE, true),
            unfilled: tui_bar_fg(0x334155),
            label:    prog_s[..],
            ..
        });
    }
    loon::text(frame, area, area.x + area.width - rc_w, area.y + 1, right_ctl[..], tui_bar_fg(0xEAE6DF));
}

fn tui_draw_tabs(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let labels: const u8[:][3] = ["1 EQ APO", "2 Visualizer", "3 Queue & Sources"];
    let sel: i64 = match m.screen {
        EqAnalysis => 0,
        Visualizer => 1,
        QueueSources => 2,
    };
    loon::tabs(frame, area, labels[..], sel, loon::Tabs {
        style:     tui_dim_style(),
        highlight: loon::StylePatch { fg: loon::ColorChange.Set { loon::rgb(0x22D3EE) }, bg: loon::ColorChange.Set { loon::rgb(TUI_BG_DECK) }, bold: loon::Toggle.On, .. },
        divider:   " │ ",
        ..
    });
    if area.width >= 72 {
        let tag = if m.zen_cassette { " [z] Exit Tape  [?] Help " } else { " KOMETA MK-II  [z] Tape  [?] Help " };
        let tw = tag.len as i32;
        loon::text(frame, area, area.x + area.width - tw, area.y, tag, tui_cream_style());
    }
}

fn tui_draw_vu_col(px_x0: i32, px_w: i32, ph: i32, rms_db: f32, pk_db: f32, hold_db: f32, is_clip: bool) {
    let rms_h = (tui_db_norm(rms_db) * max(1, ph - 1) + 0.5) as! i32;
    let pk_h = (tui_db_norm(pk_db) * max(1, ph - 1) + 0.5) as! i32;
    let hold_py = clamp(ph - 1 - ((tui_db_norm(hold_db) * max(1, ph - 1) + 0.5) as! i32), 0, ph - 1);
    for dy in ph {
        let py = ph - 1 - dy;
        let norm_y = (dy * 1.0) / max(1, ph - 1);
        let full_c = tui_rave_gradient_pixel(norm_y);
        let dim_c = loon::Pixel {
            red:   (full_c.red / 2),
            green: (full_c.green / 2),
            blue:  (full_c.blue / 2),
            alpha: 255,
        };
        for dx in px_w {
            if dy < rms_h {
                loon::surface_set(g_vu_surface, px_x0 + dx, py, full_c);
            } else if dy < pk_h {
                loon::surface_set(g_vu_surface, px_x0 + dx, py, dim_c);
            } else if dy == 0 {
                loon::surface_set(g_vu_surface, px_x0 + dx, py, loon::pixel(0x28324A));
            }
        }
    }
    if hold_db > -59.5 {
        for dx in px_w {
            loon::surface_set(g_vu_surface, px_x0 + dx, hold_py, loon::pixel(0xFDE68A));
        }
    }
    if is_clip {
        for dx in px_w {
            loon::surface_set(g_vu_surface, px_x0 + dx, 0, loon::pixel(0xE11D48));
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
    let arc_cream = loon::Style { fg: loon::rgb(0xFDE68A), bg: loon::rgb(TUI_BG_DECK), .. };
    let arc_red = loon::Style { fg: loon::rgb(0xFB7185), bg: loon::rgb(TUI_BG_DECK), .. };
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
    let box = loon::panel(frame, area, hdr, tui_cream_style());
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
            loon::surface_clear(g_vu_surface, loon::pixel(0x161B28));
            tui_draw_vu_col(0, 2, sh, v.l_rms_db, v.l_peak_db, v.l_hold_db, cl);
            tui_draw_vu_col(3, 2, sh, v.r_rms_db, v.r_peak_db, v.r_hold_db, cr);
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
        "  1-3 Tab  Switch: 1 EQ APO  |  2 Visualizer  |  3 Queue & Files",
        "  Drop     Drag & drop audio files or URLs anywhere to play immediately",
        "  Space    Play/Pause  |  -/+ Vol  |  z Tape mode  |  ? Full Keymap",
        "Press Enter, Esc, or click anywhere to start...",
    ];
    let want_h = min(area.height, (rows.len as i32) + 2);
    let want_w = min(area.width, 76);
    let modal = loon::Rect {
        area.x + max(0, (area.width - want_w) / 2),
        area.y + max(0, (area.height - want_h) / 2),
        want_w,
        want_h,
    };
    loon::fill(frame, modal, tui_surface_style());
    let box = loon::panel(frame, modal, " KOMETA MK-II — Quick Guide ", tui_cream_style());
    guard box.height >= 2 && box.width >= 20 else { return; }
    let hdr_st = loon::Style { fg: loon::rgb(0x22D3EE), bg: loon::rgb(TUI_BG_SURFACE), bold: true, .. };
    let foot_st = tui_bar_fg(0xA3E635, true);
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
    loon::fill(frame, area, tui_deck_style());
    let rows: const u8[:][14] = [
        "GLOBAL:   1-3 Tab | Space Play/Pause | -/+ Vol | </> Rate | n/N Next/Prev",
        "          z Tape | v EQ Tap | V Bars/VU | q Close UI (Bg) | Ctrl+Q Stop Daemon | ? Help",
        "EQ APO:   m Mode (Param/G10/G15/G31) | b Bypass | a AutoPreamp | u/U Preamp | R Flat",
        "          p Presets | A Import APO | E Export APO | h Phase Curve",
        "          Graphic: Left/Right Band, Up/Down Gain | Param: k/j Gain, Left/Right Freq",
        "          Param: [/] Q | f Filter Type | C Stereo Ch | i Insert Band | e On | x Del",
        "VISUALS:  Left/Right Seek +/-5s | e Toggle EQ Overlay | v Pre/Post-EQ Tap",
        "QUEUE:    Tab Switch Pane | Up/Down Select | Enter Open/Jump | a Enqueue | B Cue B",
        "          J/K Reorder | x Del | X Clear | s Shuffle | r Repeat (Off/One/All)",
        "DSP/GEN:  w WSOLA Pitch | c XF Curve | {/} XF ms | l Norm | k Limiter | t Trim",
        "          g Signal Gen On/Off | G Wave (Sine / Sweep / White / Pink)",
        "REC/DVR:  o Live WAV Rec | O Save 15s DVR Clip | B Cue Deck B | W Swap Decks A<->B",
        "DROP:     Drag & Drop files/URLs anywhere -> Open 1st & Enqueue rest (or pass CLI args)",
        "MOUSE:    Click EQ/Faders/Presets/Tabs | DblClick Num Edit | Scroll EQ=Gain, Else=Vol",
    ];
    let want_h = min(area.height, (rows.len as i32) + 2);
    let want_w = min(area.width, 90);
    let modal = loon::Rect {
        area.x + max(0, (area.width - want_w) / 2),
        area.y + max(0, (area.height - want_h) / 2),
        want_w,
        want_h,
    };
    loon::fill(frame, modal, tui_surface_style());
    let box = loon::panel(frame, modal, " KOMETA MK-II Keymap (? / Esc Close) ", tui_cream_style());
    guard box.height >= 2 && box.width >= 20 else { return; }
    let hdr_st = loon::Style { fg: loon::rgb(0x22D3EE), bg: loon::rgb(TUI_BG_SURFACE), bold: true, .. };
    for i in min(rows.len, box.height) {
        let st = if i == 0 || i == 2 || i == 6 || i == 7 || i == 9 || i == 11 || i == 12 || i == 13 { hdr_st } else { tui_surface_style() };
        loon::text(frame, box, box.x + 1, box.y + (i as i32), rows[i], st);
    }
}

fn tui_draw_footer(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    loon::fill(frame, area, tui_surface_style());
    let hints = if m.show_help {
        "Esc / ? Close | 1-3 Tab | Space Play | q Bg | ^Q Stop"
    } else if m.show_welcome {
        "Enter / Esc Start | q Bg | ^Q Stop | 1-3 Tab"
    } else if m.zen_cassette {
        "Space Play | -/+ Vol | ←/→ Seek | </> Rate | v Tap | 1-3 Tab | q Bg | ^Q Stop"
    } else {
        match m.screen {
            EqAnalysis => if m.num_edit != NumEditTarget.None {
                "Enter Apply | Tab Next | Esc Cancel | 0-9 . - k"
            } else if m.snap.eq_mode == 0 {
                "1-3 Tab | Space Play | -/+ Vol | k/j Gain | ←/→ Freq | [/] Q | m Mode | p Pres | q Bg | ^Q Stop"
            } else {
                "1-3 Tab | Space Play | -/+ Vol | ↑/↓,k/j Gain | ←/→ Band | m Mode | p Pres | q Bg | ^Q Stop"
            },
            Visualizer => "1-3 Tab | Space Play | -/+ Vol | ←/→ Seek | e EQ-ovr | v Tap | V VU | q Bg | ^Q Stop",
            QueueSources => "1-3 Tab | Space Play | -/+ Vol | Tab Pane | Enter Open | J/K Move | q Bg | ^Q Stop",
        }
    };
    let err_txt = if m.snap.last_error_len > 0 { kometa_ipc::ipc_text(m.snap.last_error, m.snap.last_error_len) } else { "" };
    let status = if m.status_len > 0 { kometa_ipc::ipc_text(m.status_msg, m.status_len) } else { err_txt };
    let status_st = if m.status_len == 0 && err_txt.len > 0 {
        tui_bar_fg(if m.snap.reconnecting { 0xFB923C } else { 0xFB7185 }, true)
    } else {
        tui_bar_fg(0x22D3EE, true)
    };
    if status.len > 0 && area.width > 40 {
        let sw = min(area.width / 3, status.len as i32);
        let hw = max(0, area.width - sw - 2);
        loon::text(frame, loon::Rect { area.x, area.y, hw, 1 }, area.x, area.y, hints, tui_bar_fg(0x94A3B8));
        loon::text(frame, loon::Rect { area.x + area.width - sw, area.y, sw, 1 }, area.x + area.width - sw, area.y, status, status_st);
    } else {
        loon::text(frame, area, area.x, area.y, hints, tui_bar_fg(0x94A3B8));
    }
}
