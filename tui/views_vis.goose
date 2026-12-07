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
    let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
    let box = loon::panel(frame, area, str(" Spectrum Analyzer (64 Log Bands | Tap:", tap, ") "), tui_accent_style());
    guard box.width >= 8 && box.height >= 3 else { return; }

    let mode = loon::SurfaceMode.HalfBlock;
    let sw, sh = loon::surface_size_for(box, mode);
    guard loon::surface_begin(g_vis_surface, sw, sh) else { return; }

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
            let norm_y = (dy as f64) / max(1, ph - 1);
            loon::surface_set(g_vis_surface, px, py, tui_spec_bar_pixel(norm_y));
        }
        if pk > 0.02 {
            let pk_y = clamp(ph - 1 - ((pk * (ph - 1) + 0.5) as! i32), 0, ph - 1);
            loon::surface_set(g_vis_surface, px, pk_y, loon::pixel(0xFFFFFF));
        }
    }
    loon::render_surface(frame, box, g_vis_surface, mode);
}

fn tui_draw_scope_panel(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    let box = loon::panel(frame, area, " Triggered Oscilloscope ", tui_dim_style());
    guard box.width >= 8 && box.height >= 3 else { return; }
    let n = clamp(m.vis.scope_len as i64, 2, 64);
    let bounds = loon::PlotBounds { x_min: 0.0, x_max: n - 1, y_min: -1.0, y_max: 1.0 };
    guard loon::canvas_begin(g_scope_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    loon::canvas_line(g_scope_canvas, loon::PlotPoint { 0.0, 0.0 }, loon::PlotPoint { n - 1, 0.0 }, tui_dim_style());
    for i in (n - 1) {
        let y0 = clamp(m.vis.scope_q[i] / 127.0, -1.0, 1.0);
        let y1 = clamp(m.vis.scope_q[i + 1] / 127.0, -1.0, 1.0);
        loon::canvas_line(g_scope_canvas, loon::PlotPoint { i, y0 }, loon::PlotPoint { i + 1, y1 }, tui_ok_style());
    }
    loon::render_canvas(frame, box, g_scope_canvas);
}

fn tui_draw_gonio_panel(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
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

    // L/R diagonal + M/S vertical axes
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.9, -0.9 }, loon::PlotPoint { 0.9, 0.9 }, tui_dim_style());
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.9, 0.9 }, loon::PlotPoint { 0.9, -0.9 }, tui_dim_style());
    let gn = clamp(m.vis.gonio_len as i64, 0, 32);
    for i in gn {
        let px = clamp(m.vis.gonio_x[i] / 127.0, -1.0, 1.0);
        let py = clamp(m.vis.gonio_y[i] / 127.0, -1.0, 1.0);
        loon::canvas_point(g_gonio_canvas, loon::PlotPoint { px, py }, tui_accent_style());
    }
    loon::render_canvas(frame, box, g_gonio_canvas);
}

// Draws View 2 (`Visualizer Deck`).
fn tui_draw_vis_view(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    var rows: loon::Rect[>..] = [];
    let top_h = clamp((area.height * 56) / 100, 4, 24);
    loon::split(area, loon::Axis.Vertical, [loon::fixed(top_h as! u16), loon::flex()], rows);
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
}
