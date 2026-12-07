// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// View 2 (`Visualizer Deck`): HalfBlock 64-band Spectrum + peak-hold,
// Braille Triggered Oscilloscope, Stereo Lissajous Goniometer, and A/B crossfade readout.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa_dsp from "..";
import kometa_ipc from "../ipc";

fn tui_draw_spectrum_panel(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&, active_border: bool = false) {
    loon::fill(frame, area, tui_deck_style());
    let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
    let eq_tag = if !m.snap.eq_bypass && m.show_spec_eq { " | +EQ" } else { "" };
    let border_st = if active_border { tui_cream_style() } else { tui_accent_style() };
    let box = loon::panel(frame, area, str(" Spectrum Analyzer (64 Log Bands | Tap:", tap, eq_tag, ") "), border_st);
    guard box.width >= 8 && box.height >= 4 else { return; }

    let spec_area = loon::Rect { box.x, box.y, box.width, box.height - 1 };
    let mode = loon::SurfaceMode.HalfBlock;
    let sw, sh = loon::surface_size_for(spec_area, mode);
    guard loon::surface_begin(g_vis_surface, sw, sh) else { return; }
    loon::surface_clear(g_vis_surface, loon::pixel(TUI_BG_DECK));

    let pw = g_vis_surface.width;
    let ph = g_vis_surface.height;
    let n_bands = clamp(m.vis.band_count as i64, 1, 64);

    if !m.snap.eq_bypass && m.show_spec_eq {
        for px in pw {
            if px % 2 == 0 {
                let ei = clamp((px * (TUI_EQ_CURVE_POINTS - 1)) / max(1, pw - 1), 0, TUI_EQ_CURVE_POINTS - 1);
                let eq_norm = clamp(((m.mag_db[ei] as f64) + 24.0) / 48.0, 0.0, 1.0);
                let eq_y = clamp(ph - 1 - ((eq_norm * (ph - 1) + 0.5) as! i32), 0, ph - 1);
                loon::surface_set(g_vis_surface, px, eq_y, loon::pixel(0x22D3EE));
            }
        }
    }

    for px in pw {
        let bi = clamp((px * n_bands) / max(1, pw), 0, n_bands - 1);
        let lvl = (m.vis.levels_q[bi] as f64) / 255.0;
        let pk = (m.vis.peaks_q[bi] as f64) / 255.0;
        let bar_h = clamp((lvl * ph + 0.5) as! i32, 0, ph);
        for dy in bar_h {
            let py = ph - 1 - dy;
            let norm_y = (dy * 1.0) / max(1, ph - 1);
            loon::surface_set(g_vis_surface, px, py, tui_rave_gradient_pixel(norm_y));
        }
        if pk > 0.02 {
            let raw_pk_y = clamp(ph - 1 - ((pk * (ph - 1) + 0.5) as! i32), 0, ph - 1);
            let bar_top_y = max(0, ph - bar_h);
            let pk_y = min(raw_pk_y, bar_top_y);
            loon::surface_set(g_vis_surface, px, pk_y, loon::pixel(0xFDE68A));
        }
    }
    loon::render_surface(frame, spec_area, g_vis_surface, mode);

    let ax_y = box.y + box.height - 1;
    loon::text(frame, box, box.x, ax_y, "20Hz", tui_dim_style());
    if box.width >= 44 {
        loon::text(frame, box, box.x + (box.width * 23) / 100, ax_y, "100Hz", tui_dim_style());
        loon::text(frame, box, box.x + (box.width * 56) / 100, ax_y, "1kHz", tui_dim_style());
        loon::text(frame, box, box.x + (box.width * 88) / 100, ax_y, "10kHz", tui_dim_style());
    }
    if box.width >= 18 {
        loon::text(frame, box, box.x + box.width - 5, ax_y, "20kHz", tui_dim_style());
    }
}

fn tui_draw_scope_panel(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&, active_border: bool = false) {
    loon::fill(frame, area, tui_deck_style());
    let border_st = if active_border { tui_cream_style() } else { tui_dim_style() };
    let box = loon::panel(frame, area, " Triggered Oscilloscope ", border_st);
    guard box.width >= 8 && box.height >= 3 else { return; }
    let n = clamp(m.vis.scope_len as i64, 2, 64);
    let bounds = loon::PlotBounds { x_min: 0.0, x_max: n - 1, y_min: -1.0, y_max: 1.0 };
    guard loon::canvas_begin(g_scope_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    loon::canvas_line(g_scope_canvas, loon::PlotPoint { 0.0, 0.0 }, loon::PlotPoint { n - 1, 0.0 }, loon::Style { fg: loon::rgb(0x334155), bg: loon::rgb(TUI_BG_DECK), .. });
    loon::render_canvas(frame, box, g_scope_canvas);
    loon::canvas_clear(g_scope_canvas);
    for i in (n - 1) {
        let y0 = clamp(m.vis.scope_q[i] / 127.0, -1.0, 1.0);
        let y1 = clamp(m.vis.scope_q[i + 1] / 127.0, -1.0, 1.0);
        loon::canvas_line(g_scope_canvas, loon::PlotPoint { i, y0 }, loon::PlotPoint { i + 1, y1 }, tui_ok_style());
    }
    loon::render_canvas(frame, box, g_scope_canvas);
}

fn tui_draw_gonio_panel(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&, active_border: bool = false) {
    loon::fill(frame, area, tui_deck_style());
    let xfade_lbl: u8[>..] = if m.vis.crossfading {
        var pct_s: u8[>..] = [];
        let xf_raw = if m.vis.crossfade_a != m.vis.crossfade_a { 0.0 } else { clamp(m.vis.crossfade_a, 0.0, 1.0) };
        tui_fmt_pct3((xf_raw * 100.0 + 0.5) as! i64, pct_s);
        str(" Goniometer [XF:", pct_s[..], "] ")
    } else if m.snap.active_deck != 0 {
        " Lissajous Goniometer [Deck B] "
    } else {
        " Lissajous Goniometer "
    };
    let border_st = if active_border { tui_cream_style() } else { tui_dim_style() };
    let box = loon::panel(frame, area, xfade_lbl[..], border_st);
    guard box.width >= 8 && box.height >= 3 else { return; }
    let bounds = loon::PlotBounds { x_min: -1.0, x_max: 1.0, y_min: -1.0, y_max: 1.0 };
    guard loon::canvas_begin(g_gonio_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    // L/R diagonals and M/S axes rendered cleanly underneath phosphor dots
    let ax_st = loon::Style { fg: loon::rgb(0x334155), bg: loon::rgb(TUI_BG_DECK), .. };
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.9, -0.9 }, loon::PlotPoint { 0.9, 0.9 }, ax_st);
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.9, 0.9 }, loon::PlotPoint { 0.9, -0.9 }, ax_st);
    loon::render_canvas(frame, box, g_gonio_canvas);
    loon::canvas_clear(g_gonio_canvas);

    let count = min(m.gonio_hist_head, TUI_GONIO_TRAIL_FRAMES);
    if count > 0 {
        for age_rev in count {
            let age = (count - 1) - age_rev;
            let slot = (m.gonio_hist_head - 1 - age) % TUI_GONIO_TRAIL_FRAMES;
            let base = slot * TUI_GONIO_FRAME_PTS;
            let gn = clamp(m.gonio_hist_len[slot] as i64, 0, TUI_GONIO_FRAME_PTS);
            let pst = if age == 0 {
                if m.clip_hold_l > 0 || m.clip_hold_r > 0 { tui_magenta_style() } else { tui_accent_style() }
            } else if age <= 2 {
                loon::Style { fg: loon::rgb(0xFDE68A), bg: loon::rgb(TUI_BG_DECK), .. }
            } else if age <= 4 {
                loon::Style { fg: loon::rgb(0x3B82F6), bg: loon::rgb(TUI_BG_DECK), .. }
            } else {
                loon::Style { fg: loon::rgb(0x312E81), bg: loon::rgb(TUI_BG_DECK), .. }
            };
            for i in gn {
                let px = clamp(m.gonio_hist_x[base + i] / 127.0, -1.0, 1.0);
                let py = clamp(m.gonio_hist_y[base + i] / 127.0, -1.0, 1.0);
                loon::canvas_point(g_gonio_canvas, loon::PlotPoint { px, py }, pst);
            }
        }
    } else {
        let gn = clamp(m.vis.gonio_len as i64, 0, TUI_GONIO_FRAME_PTS);
        for i in gn {
            let px = clamp(m.vis.gonio_x[i] / 127.0, -1.0, 1.0);
            let py = clamp(m.vis.gonio_y[i] / 127.0, -1.0, 1.0);
            loon::canvas_point(g_gonio_canvas, loon::PlotPoint { px, py }, tui_accent_style());
        }
    }
    loon::render_canvas(frame, box, g_gonio_canvas);
}

fn tui_draw_zen_spool(cx: f64, cy: f64, r_tape: f64, angle: f64, is_playing: bool) {
    let hub_st = if is_playing { tui_accent_style() } else { tui_dim_style() };
    let tape_outer_st = tui_cream_style();
    let tape_fill_st = if is_playing { tui_amber_style() } else { tui_dim_style() };

    var r: f64 = 0.31;
    while r < r_tape - 0.05 {
        loon::canvas_circle(g_gonio_canvas, loon::PlotPoint { cx, cy }, r, tape_fill_st);
        r += 0.08;
    }
    loon::canvas_circle(g_gonio_canvas, loon::PlotPoint { cx, cy }, r_tape, tape_outer_st);
    loon::canvas_circle(g_gonio_canvas, loon::PlotPoint { cx, cy }, 0.25, hub_st);

    for k in 3 {
        let th = angle + (k * 2.0943951);
        loon::canvas_line(g_gonio_canvas, loon::PlotPoint { cx, cy },
            loon::PlotPoint { cx + 0.24 * kometa_dsp::dsp_cos(th), cy + 0.24 * kometa_dsp::dsp_sin(th) }, hub_st);
    }
}

fn tui_draw_zen_rave_strip(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    guard area.height >= 2 && area.width >= 16 else { return; }
    let box = loon::panel(frame, area, " Rave Glow Spectrum ", tui_dim_style());
    guard box.height >= 1 && box.width >= 8 else { return; }
    let sw, sh = loon::surface_size_for(box, loon::SurfaceMode.HalfBlock);
    guard loon::surface_begin(g_vis_surface, sw, sh) else { return; }
    loon::surface_clear(g_vis_surface, loon::pixel(TUI_BG_DECK));
    let pw = g_vis_surface.width;
    let ph = g_vis_surface.height;
    let n_bands = clamp(m.vis.band_count as i64, 1, 64);
    for px in pw {
        let bi = clamp((px * n_bands) / max(1, pw), 0, n_bands - 1);
        let lvl = (m.vis.levels_q[bi] as f64) / 255.0;
        let bar_h = clamp((lvl * ph + 0.5) as! i32, 0, ph);
        for dy in bar_h {
            let py = ph - 1 - dy;
            let norm_y = (dy * 1.0) / max(1, ph - 1);
            loon::surface_set(g_vis_surface, px, py, tui_rave_gradient_pixel(norm_y));
        }
    }
    loon::render_surface(frame, box, g_vis_surface, loon::SurfaceMode.HalfBlock);
}

fn tui_draw_cassette_zen(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    var top = area;
    var strip = loon::Rect { .. };
    if area.height >= 17 {
        let glow_h: i32 = if area.height >= 24 { 5 } else { 4 };
        var rows: loon::Rect[>..] = [];
        loon::split(area, loon::Axis.Vertical, [loon::flex(), loon::fixed(glow_h as! u16)], rows);
        top = rows[0];
        strip = rows[1];
    }

    loon::fill(frame, top, tui_surface_style());
    let shell_rect = if top.width >= 76 {
        let pad_x = min(6, (top.width - 70) / 2);
        loon::Rect { top.x + pad_x, top.y, top.width - pad_x * 2, top.height }
    } else {
        top
    };
    loon::fill(frame, shell_rect, loon::Style { fg: loon::rgb(0xEAE6DF), bg: loon::rgb(0x161B28), .. });
    let box = loon::panel(frame, shell_rect, " KOMETA MK-II  CrO2 TYPE II  90min ", tui_cream_style());
    guard box.width >= 20 && box.height >= 4 else { return; }

    let s .= m.snap;
    let title = tui_track_display_name(s);
    let label_st = loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0xFDE68A), bold: true, .. };
    let label_rect = loon::Rect { box.x + 1, box.y, max(1, box.width - 2), 1 };
    loon::fill(frame, label_rect, label_st);
    let pres = if s.eq_preset_len > 0 { kometa_ipc::ipc_text(s.eq_preset, s.eq_preset_len) } else { "CUSTOM" };
    loon::text(frame, label_rect, label_rect.x + 1, label_rect.y, str("SIDE A  ", title), label_st);
    if label_rect.width >= 36 {
        let side_tag: u8[>..] = if s.recording {
            var r_s: u8[>..] = [];
            tui_fmt_mmss(s.rec_ms, r_s);
            str("[*REC ", r_s[..], " EQ:", pres, "] ")
        } else if s.dvr_secs > 0 {
            str("[DVR:", s.dvr_secs, "s EQ:", pres, "] ")
        } else {
            str("[EQ:", pres, "] ")
        };
        let tag_st = if s.recording {
            loon::Style { fg: loon::rgb(0xFFFFFF), bg: loon::rgb(0xE11D48), bold: true, .. }
        } else {
            label_st
        };
        loon::text(frame, label_rect, label_rect.x + label_rect.width - (side_tag.len as i32), label_rect.y, side_tag[..], tag_st);
    }

    let pos_ms = if s.playing && m.vis.seq > 0 { m.vis.position_ms } else { s.position_ms };
    let frac = if s.is_live {
        0.5
    } else if s.duration_ms > 0 {
        clamp((pos_ms * 1.0) / (s.duration_ms * 1.0), 0.0, 1.0)
    } else {
        0.0
    };

    let has_btns = box.height >= 6;
    let reserved_bottom: i32 = if has_btns { 3 } else { 1 };
    let win_h = max(3, box.height - reserved_bottom - 1);
    let win_rect = loon::Rect { box.x + 2, box.y + 1, max(12, box.width - 4), win_h };
    loon::fill(frame, win_rect, tui_deck_style());

    let hx = max(1.6, (win_rect.width * 0.5) / max(1.0, win_rect.height * 1.0));
    let bounds = loon::PlotBounds { x_min: -hx, x_max: hx, y_min: -1.0, y_max: 1.0 };
    if loon::canvas_begin(g_gonio_canvas, win_rect.width, win_rect.height, bounds, loon::Marker.Braille) {
        let frame_st = loon::Style { fg: loon::rgb(0x334155), bg: loon::rgb(TUI_BG_DECK), .. };
        let tape_line_st = if s.playing && !s.paused { tui_amber_style() } else { tui_dim_style() };
        let sx = min(hx * 0.50, 1.45);
        loon::canvas_rectangle(g_gonio_canvas, loon::PlotPoint { -sx * 0.42, -0.48 }, loon::PlotPoint { sx * 0.42, 0.48 }, frame_st);
        loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -sx * 0.9, -0.82 }, loon::PlotPoint { sx * 0.9, -0.82 }, tape_line_st);
        loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -sx * 0.9, 0.82 }, loon::PlotPoint { sx * 0.9, 0.82 }, frame_st);
        for ti in 5 {
            let tx = -sx * 0.30 + ti * (sx * 0.15);
            loon::canvas_line(g_gonio_canvas, loon::PlotPoint { tx, -0.18 }, loon::PlotPoint { tx, 0.18 }, tui_cream_style());
        }

        let r_left = 0.34 + 0.48 * (1.0 - frac);
        let r_right = 0.34 + 0.48 * frac;
        let spinning = s.playing && !s.paused;
        tui_draw_zen_spool(-sx, 0.0, r_left, m.reel_phase, spinning);
        tui_draw_zen_spool(sx, 0.0, r_right, m.reel_phase + 0.4, spinning);
        loon::render_canvas(frame, win_rect, g_gonio_canvas);
    }

    var pos_s:  u8[>..] = [];
    var dur_s:  u8[>..] = [];
    var lu_s:   u8[>..] = [];
    var rate_s: u8[>..] = [];
    tui_fmt_mmss(pos_ms, pos_s);
    tui_fmt_mmss(s.duration_ms, dur_s);
    tui_fmt_meter_db(m.vis.lufs_s_db, -69.5, lu_s);
    tui_fmt_fixed2(s.playback_rate, rate_s);
    var pct_s: u8[>..] = [];
    tui_fmt_pct3((clamp(frac, 0.0, 1.0) * 100.0 + 0.5) as! i64, pct_s);
    let state_s = if !s.playing { "STOP" } else if s.paused { "PAUSE" } else { "PLAY" };
    let foot = str("[", state_s, "]  ", pos_s[..], "/", dur_s[..], " (", pct_s[..], ")  LUFS-S:", lu_s[..], "  ", rate_s[..], "x");
    let readout_y = box.y + 1 + win_h;
    let fx = box.x + max(0, (box.width - (foot.len as i32)) / 2);
    loon::text(frame, box, fx, readout_y, foot[..], tui_accent_style());

    if has_btns && box.width >= TUI_ZEN_BAR_W_CORE {
        let bar_w = if box.width >= TUI_ZEN_BAR_W { TUI_ZEN_BAR_W } else { TUI_ZEN_BAR_W_CORE };
        let by = box.y + box.height - 1;
        let bx = box.x + max(0, (box.width - bar_w) / 2);
        m.zen_btns_rect = loon::Rect { bx, by, bar_w, 1 };
        loon::text(frame, box, box.x + 1, by, "o", tui_dim_style());
        if box.width >= 4 {
            loon::text(frame, box, box.x + box.width - 2, by, "o", tui_dim_style());
        }
        let b0_st = tui_cream_style();
        let b1_st = if s.playing && !s.paused {
            loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0xA3E635), bold: true, .. }
        } else {
            loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0x22D3EE), bold: true, .. }
        };
        let b2_st = if s.vis_tap_pre_eq { tui_amber_style() } else { tui_accent_style() };
        loon::text(frame, box, bx + TUI_ZEN_BTN_X0[0], by, "[<< Prev ]", b0_st);
        loon::text(frame, box, bx + TUI_ZEN_BTN_X0[1], by, "[Space Play/Pause]", b1_st);
        loon::text(frame, box, bx + TUI_ZEN_BTN_X0[2], by, "[v Tap]", b2_st);
        loon::text(frame, box, bx + TUI_ZEN_BTN_X0[3], by, "[>> Next]", b0_st);
        if bar_w >= TUI_ZEN_BAR_W {
            let rec_st = if s.recording {
                loon::Style { fg: loon::rgb(0xFFFFFF), bg: loon::rgb(0xE11D48), bold: true, .. }
            } else {
                loon::Style { fg: loon::rgb(0xFB7185), bg: loon::rgb(0x1E293B), bold: true, .. }
            };
            let clip_st = loon::Style { fg: loon::rgb(0x22D3EE), bg: loon::rgb(0x1E293B), bold: true, .. };
            loon::text(frame, box, bx + TUI_ZEN_BTN_X0[4], by, if s.recording { "[* REC]" } else { "[o REC]" }, rec_st);
            loon::text(frame, box, bx + TUI_ZEN_BTN_X0[5], by, "[O Clip]", clip_st);
        }
    }

    if strip.height >= 2 {
        tui_draw_zen_rave_strip(frame, strip, m);
    }
}

fn tui_draw_vis_placeholder(frame: loon::Frame&, area: loon::Rect, widget: VisWidgetKind, active_border: bool) {
    loon::fill(frame, area, tui_deck_style());
    let border_st = if active_border { tui_cream_style() } else { tui_dim_style() };
    let box = loon::panel(frame, area, str(" ", vis_widget_title(widget), " "), border_st);
    guard box.width >= 10 && box.height >= 1 else { return; }
    let hint = "[m] Cycle Widget";
    let tx = box.x + max(0, (box.width - (hint.len as i32)) / 2);
    let ty = box.y + box.height / 2;
    loon::text(frame, box, tx, ty, hint, tui_dim_style());
}

fn tui_draw_vis_telemetry(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    guard area.height >= 1 && area.width >= 20 else { return; }
    let v .= m.vis;
    let rail_vis = m.last_area_w >= 90 && m.vis_layout.show_meter_rail;
    if m.last_area_w >= 90 {
        var bal_s: u8[>..] = [];
        tui_fmt_signed2(v.balance, bal_s);
        let multi = m.snap.crossfading || m.snap.active_deck != 0;
        var line: u8[>..] = [];
        if multi {
            line.append(str("Deck:", if m.snap.active_deck == 0 { "A" } else { "B" }, " | "));
        }
        line.append(str("Bal:", bal_s[..]));
        if multi {
            line.append(str(" | XF:", m.snap.crossfade_ms, "ms"));
        }
        line.append(str(
            if !m.snap.eq_bypass && m.show_spec_eq { " | EQ-ovr:ON" } else { " | [e]EQ-ovr" },
            if m.snap.gen_active { " | Gen:RUN" } else { "" },
        ));
        if !rail_vis {
            let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
            line.append(str(" | Tap:", tap));
        }
        if m.snap.recording {
            line.append(str(" | REC:", m.snap.rec_ms / 1000, "s"));
        } else if m.snap.dvr_secs > 0 {
            line.append(str(" | DVR:", m.snap.dvr_secs, "s"));
        }
        if m.snap.cued_active {
            line.append(str(" | Cue:", kometa_ipc::ipc_text(m.snap.cued_title, m.snap.cued_title_len)));
        }
        loon::text(frame, area, area.x, area.y, line[..], if m.snap.recording { tui_clip_style() } else { tui_dim_style() });
        return;
    }
    var lp_s: u8[>..] = [];
    var rp_s: u8[>..] = [];
    var hl_s: u8[>..] = [];
    var hr_s: u8[>..] = [];
    var lu_s: u8[>..] = [];
    var cr_s: u8[>..] = [];
    tui_fmt_meter_db(v.l_peak_db, -99.5, lp_s);
    tui_fmt_meter_db(v.r_peak_db, -99.5, rp_s);
    tui_fmt_meter_db(v.l_hold_db, -99.5, hl_s);
    tui_fmt_meter_db(v.r_hold_db, -99.5, hr_s);
    tui_fmt_meter_db(v.lufs_s_db, -69.5, lu_s);
    tui_fmt_signed2(v.correlation, cr_s);
    let cl = if v.clip_l || m.clip_hold_l > 0 { " CLIP-L" } else { "" };
    let cr = if v.clip_r || m.clip_hold_r > 0 { " CLIP-R" } else { "" };
    let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
    let line = str("Pk:", lp_s[..], "/", rp_s[..], " Hold:", hl_s[..], "/", hr_s[..], cl, cr, " | LUFS:", lu_s[..], " | Corr:", cr_s[..], " | ", tap);
    loon::text(frame, area, area.x, area.y, line[..], if v.clip_l || v.clip_r { tui_clip_style() } else { tui_dim_style() });
}

// Draws View 2 (`Visualizer Deck`).
fn tui_draw_vis_view(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    var deck_area = area;
    var tel_area = loon::Rect { .. };
    let has_tel = area.height >= 12;
    if has_tel {
        var rows: loon::Rect[>..] = [];
        loon::split(area, loon::Axis.Vertical, [loon::flex(), loon::fixed(1)], rows);
        deck_area = rows[0];
        tel_area = rows[1];
    }
    vis_layout_compute_rects(m.vis_layout, deck_area);
    let leaf_count = vis_layout_count_leaves(m.vis_layout);
    for i in VIS_MAX_NODES {
        if m.vis_layout.nodes[i].kind != VisNodeKind.Leaf { continue; }
        let r = m.vis_layout.leaf_rects[i];
        if r.width <= 0 || r.height <= 0 { continue; }
        if m.vis_layout.solo_zoom && (i as! i8) != m.vis_layout.active_leaf { continue; }
        let is_active = leaf_count > 1 && !m.vis_layout.solo_zoom && (i as! i8) == m.vis_layout.active_leaf;
        match m.vis_layout.nodes[i].widget {
            SpecBars => { tui_draw_spectrum_panel(frame, r, m, is_active); },
            Oscilloscope => { tui_draw_scope_panel(frame, r, m, is_active); },
            Goniometer => { tui_draw_gonio_panel(frame, r, m, is_active); },
            _ => { tui_draw_vis_placeholder(frame, r, m.vis_layout.nodes[i].widget, is_active); },
        }
    }
    if has_tel && tel_area.height >= 1 {
        tui_draw_vis_telemetry(frame, tel_area, m);
    }
}
