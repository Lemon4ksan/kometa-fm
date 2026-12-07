// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// View 2 (`Visualizer Deck`): HalfBlock 64-band Spectrum + peak-hold,
// Braille Triggered Oscilloscope, Stereo Lissajous Goniometer, and A/B crossfade readout.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa_ipc from "../ipc";

fn tui_spec_bar_pixel(norm_y: f64) -> loon::Pixel {
    if norm_y > 0.85 { return loon::pixel(0xEF4444); }
    if norm_y > 0.60 { return loon::pixel(0xFACC15); }
    if norm_y > 0.30 { return loon::pixel(0x4ADE80); }
    return loon::pixel(0x52D1DC);
}

fn tui_draw_spectrum_panel(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
    let box = loon::panel(frame, area, str(" Spectrum Analyzer (64 Log Bands | Tap:", tap, ") "), tui_accent_style());
    guard box.width >= 8 && box.height >= 4 else { return; }

    let spec_area = loon::Rect { box.x, box.y, box.width, box.height - 1 };
    let mode = loon::SurfaceMode.HalfBlock;
    let sw, sh = loon::surface_size_for(spec_area, mode);
    guard loon::surface_begin(g_vis_surface, sw, sh) else { return; }
    loon::surface_clear(g_vis_surface, loon::pixel(TUI_BG_DECK));

    let pw = g_vis_surface.width;
    let ph = g_vis_surface.height;
    let n_bands = clamp(m.vis.band_count as i64, 1, 64);

    for px in pw {
        let bi = clamp((px * n_bands) / max(1, pw), 0, n_bands - 1);
        let lvl = (m.vis.levels_q[bi] as f64) / 255.0;
        let pk = (m.vis.peaks_q[bi] as f64) / 255.0;
        let bar_h = (lvl * ph + 0.5) as! i32;
        for dy in bar_h {
            let py = ph - 1 - dy;
            let norm_y = (dy * 1.0) / max(1, ph - 1);
            loon::surface_set(g_vis_surface, px, py, tui_rave_gradient_pixel(norm_y));
        }
        if pk > 0.02 {
            let pk_y = clamp(ph - 1 - ((pk * (ph - 1) + 0.5) as! i32), 0, ph - 1);
            loon::surface_set(g_vis_surface, px, pk_y, loon::pixel(0xFDE68A));
        }
        if !m.snap.eq_bypass && (px % 2 == 0) {
            let ei = clamp((px * (TUI_EQ_CURVE_POINTS - 1)) / max(1, pw - 1), 0, TUI_EQ_CURVE_POINTS - 1);
            let eq_norm = clamp(((m.mag_db[ei] as f64) + 24.0) / 48.0, 0.0, 1.0);
            let eq_y = clamp(ph - 1 - ((eq_norm * (ph - 1) + 0.5) as! i32), 0, ph - 1);
            loon::surface_set(g_vis_surface, px, eq_y, loon::pixel(0x22D3EE));
        }
    }
    loon::render_surface(frame, spec_area, g_vis_surface, mode);

    let ax_y = box.y + box.height - 1;
    loon::text(frame, box, box.x, ax_y, "30Hz", tui_dim_style());
    if box.width >= 44 {
        loon::text(frame, box, box.x + (box.width * 22) / 100, ax_y, "100Hz", tui_dim_style());
        loon::text(frame, box, box.x + (box.width * 48) / 100, ax_y, "1kHz", tui_dim_style());
        loon::text(frame, box, box.x + (box.width * 76) / 100, ax_y, "8kHz", tui_dim_style());
    }
    if box.width >= 18 {
        loon::text(frame, box, box.x + box.width - 5, ax_y, "16kHz", tui_dim_style());
    }
}

fn tui_draw_scope_panel(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let box = loon::panel(frame, area, " Triggered Oscilloscope ", tui_dim_style());
    guard box.width >= 8 && box.height >= 3 else { return; }
    let n = clamp(m.vis.scope_len as i64, 2, 64);
    let bounds = loon::PlotBounds { x_min: 0.0, x_max: n - 1, y_min: -1.0, y_max: 1.0 };
    guard loon::canvas_begin(g_scope_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    loon::canvas_line(g_scope_canvas, loon::PlotPoint { 0.0, 0.0 }, loon::PlotPoint { n - 1, 0.0 }, loon::Style { fg: loon::rgb(0x334155), bg: loon::rgb(TUI_BG_DECK), .. });
    for i in (n - 1) {
        let y0 = clamp(m.vis.scope_q[i] / 127.0, -1.0, 1.0);
        let y1 = clamp(m.vis.scope_q[i + 1] / 127.0, -1.0, 1.0);
        loon::canvas_line(g_scope_canvas, loon::PlotPoint { i, y0 }, loon::PlotPoint { i + 1, y1 }, tui_ok_style());
    }
    loon::render_canvas(frame, box, g_scope_canvas);
}

fn tui_draw_gonio_panel(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let xfade_lbl = if m.vis.crossfading {
        let pct = (m.vis.crossfade_a * 100.0 + 0.5) as! i64;
        str(" Goniometer [XF:", pct, "%] ")
    } else {
        str(" Lissajous Goniometer [Deck ", if m.snap.active_deck == 0 { "A" } else { "B" }, "] ")
    };
    let box = loon::panel(frame, area, xfade_lbl[..], tui_dim_style());
    guard box.width >= 8 && box.height >= 3 else { return; }
    let bounds = loon::PlotBounds { x_min: -1.0, x_max: 1.0, y_min: -1.0, y_max: 1.0 };
    guard loon::canvas_begin(g_gonio_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    // L/R diagonals and M/S axes
    let ax_st = loon::Style { fg: loon::rgb(0x334155), bg: loon::rgb(TUI_BG_DECK), .. };
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.9, -0.9 }, loon::PlotPoint { 0.9, 0.9 }, ax_st);
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.9, 0.9 }, loon::PlotPoint { 0.9, -0.9 }, ax_st);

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

fn tui_draw_cassette_zen(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    let deck_h: i32 = if area.height >= 18 { 7 } else { 5 };
    var rows: loon::Rect[>..] = [];
    loon::split(area, loon::Axis.Vertical, [loon::fixed(deck_h as! u16), loon::flex()], rows);

    let top = rows[0];
    loon::fill(frame, top, tui_surface_style());
    let box = loon::panel(frame, top, " KOMETA MK-II  CrO2 TYPE II  90min ", tui_cream_style());
    if box.width >= 20 && box.height >= 2 {
        let s .= m.snap;
        let title = if s.icy_title_len > 0 {
            kometa_ipc::ipc_text(s.icy_title, s.icy_title_len)
        } else if s.title_len > 0 {
            kometa_ipc::ipc_text(s.title, s.title_len)
        } else if s.uri_len > 0 {
            kometa_ipc::ipc_text(s.uri, s.uri_len)
        } else {
            "NO CASSETTE INSERTED"
        };
        let label_st = loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0xFDE68A), bold: true, .. };
        let label_rect = loon::Rect { box.x + 1, box.y, max(1, box.width - 2), 1 };
        loon::fill(frame, label_rect, label_st);
        let pres = if s.eq_preset_len > 0 { kometa_ipc::ipc_text(s.eq_preset, s.eq_preset_len) } else { "CUSTOM" };
        loon::text(frame, label_rect, label_rect.x + 1, label_rect.y, str("SIDE A  ", title), label_st);
        if label_rect.width >= 36 {
            let side_tag = str("[EQ:", pres, "] ");
            loon::text(frame, label_rect, label_rect.x + label_rect.width - (side_tag.len as i32), label_rect.y, side_tag[..], label_st);
        }

        if box.height >= 3 {
            let pos_ms = if s.playing && m.vis.seq > 0 { m.vis.position_ms } else { s.position_ms };
            let frac = if s.is_live {
                0.5
            } else if s.duration_ms > 0 {
                clamp((pos_ms * 1.0) / (s.duration_ms * 1.0), 0.0, 1.0)
            } else {
                0.0
            };
            let max_spool = clamp((box.width - 28) / 4, 1, 8) as i64;
            let left_n = max(1, ((1.0 - frac) * max_spool + 0.5) as! i64);
            let right_n = max(1, (frac * max_spool + 0.5) as! i64);
            let r0 = tui_reel_glyph(m.reel_phase);
            let r1 = tui_reel_glyph(m.reel_phase + 4.0);
            var tape_line: u8[>..] = [];
            tape_line.push('(');
            for _ in left_n { tape_line.push('#'); }
            tape_line.append(str("(", r0, ")"));
            for _ in left_n { tape_line.push('#'); }
            tape_line.append(if s.is_live { ")===[~LIVE~]===(" } else { ")===[===>]===(" });
            for _ in right_n { tape_line.push('#'); }
            tape_line.append(str("(", r1, ")"));
            for _ in right_n { tape_line.push('#'); }
            tape_line.push(')');
            let tx = box.x + max(0, (box.width - (tape_line.len as i32)) / 2);
            let ry = box.y + (if box.height >= 4 { 2 } else { 1 });
            let tst = if s.playing && !s.paused { tui_amber_style() } else { tui_dim_style() };
            loon::text(frame, box, tx, ry, tape_line[..], tst);
        }

        if box.height >= 4 {
            var pos_s: u8[>..] = [];
            var dur_s: u8[>..] = [];
            var lu_s:  u8[>..] = [];
            let pos_ms = if s.playing && m.vis.seq > 0 { m.vis.position_ms } else { s.position_ms };
            tui_fmt_mmss(pos_ms, pos_s);
            tui_fmt_mmss(s.duration_ms, dur_s);
            tui_fmt_fixed1(m.vis.lufs_s_db, lu_s);
            let state_s = if !s.playing { "STOP " } else if s.paused { "PAUSE" } else { "PLAY " };
            let foot = str("[", state_s, "]  CNT ", pos_s[..], "/", dur_s[..], "  LUFS:", lu_s[..], "  Tap:", if s.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" });
            let fx = box.x + max(0, (box.width - (foot.len as i32)) / 2);
            loon::text(frame, box, fx, box.y + box.height - 1, foot[..], tui_accent_style());
        }
    }

    if rows.len >= 2 {
        tui_draw_vis_view(frame, rows[1], m);
    }
}

fn tui_draw_vis_telemetry(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    guard area.height >= 1 && area.width >= 20 else { return; }
    let v .= m.vis;
    if m.last_area_w >= 90 {
        var bal_s:  u8[>..] = [];
        var rate_s: u8[>..] = [];
        tui_fmt_fixed2(v.balance, bal_s);
        tui_fmt_fixed2(m.snap.playback_rate, rate_s);
        let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
        let line = str("Deck:", if m.snap.active_deck == 0 { "A" } else { "B" },
            " | Bal:", bal_s[..],
            " | Rate:", rate_s[..], "x | XF:", m.snap.crossfade_ms, "ms | Tap:", tap,
            if m.snap.gen_active { " | Gen:RUN" } else { "" });
        loon::text(frame, area, area.x, area.y, line[..], tui_dim_style());
        return;
    }
    var lp_s: u8[>..] = [];
    var rp_s: u8[>..] = [];
    var hl_s: u8[>..] = [];
    var hr_s: u8[>..] = [];
    var lu_s: u8[>..] = [];
    var cr_s: u8[>..] = [];
    tui_fmt_fixed1(v.l_peak_db, lp_s);
    tui_fmt_fixed1(v.r_peak_db, rp_s);
    tui_fmt_fixed1(v.l_hold_db, hl_s);
    tui_fmt_fixed1(v.r_hold_db, hr_s);
    tui_fmt_fixed1(v.lufs_s_db, lu_s);
    tui_fmt_fixed2(v.correlation, cr_s);
    let cl = if v.clip_l || m.clip_hold_l > 0 { " CLIP-L" } else { "" };
    let cr = if v.clip_r || m.clip_hold_r > 0 { " CLIP-R" } else { "" };
    let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
    let line = str("Pk:", lp_s[..], "/", rp_s[..], " Hold:", hl_s[..], "/", hr_s[..], cl, cr, " | LUFS:", lu_s[..], " | Corr:", cr_s[..], " | ", tap);
    loon::text(frame, area, area.x, area.y, line[..], if v.clip_l || v.clip_r { tui_clip_style() } else { tui_dim_style() });
}

// Draws View 2 (`Visualizer Deck`).
fn tui_draw_vis_view(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    var rows: loon::Rect[>..] = [];
    let top_h = clamp((area.height * 54) / 100, 4, 24);
    let tel_h: i32 = if area.height >= 12 { 1 } else { 0 };
    if tel_h > 0 {
        loon::split(area, loon::Axis.Vertical, [loon::fixed(top_h as! u16), loon::flex(), loon::fixed(1)], rows);
    } else {
        loon::split(area, loon::Axis.Vertical, [loon::fixed(top_h as! u16), loon::flex()], rows);
    }
    tui_draw_spectrum_panel(frame, rows[0], m);

    if rows[1].width >= 56 && rows[1].height >= 5 {
        var cols: loon::Rect[>..] = [];
        loon::split(rows[1], loon::Axis.Horizontal, [loon::flex(6), loon::flex(4)], cols);
        tui_draw_scope_panel(frame, cols[0], m);
        tui_draw_gonio_panel(frame, cols[1], m);
    } else if rows[1].height >= 8 {
        var subs: loon::Rect[>..] = [];
        loon::split(rows[1], loon::Axis.Vertical, [loon::flex(), loon::flex()], subs);
        tui_draw_scope_panel(frame, subs[0], m);
        tui_draw_gonio_panel(frame, subs[1], m);
    } else {
        tui_draw_scope_panel(frame, rows[1], m);
    }
    if tel_h > 0 && rows.len >= 3 {
        tui_draw_vis_telemetry(frame, rows[2], m);
    }
}
