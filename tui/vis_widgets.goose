// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// 15 built-in Visualizer Deck widgets, UI-thread scratch buffers, and 3-tab Picker modal.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa from "..";
import kometa_ipc from "../ipc";

const VIS_WF_ROWS: i64 = 64;
const VIS_WF_COLS: i64 = 64;

struct VisUiScratch {
    wf_bins:        u8[4096] = [0; 4096],
    wf_head:        i64      = 0,
    wf_len:         i64      = 0,
    wf_last_seq:    u64      = 0,
    prev_scope:     i8[64]   = [0; 64],
    curr_scope:     i8[64]   = [0; 64],
    prev_scope_len: i64      = 0,
    curr_scope_len: i64      = 0,
    prev_scope_seq: u64      = 0,
}

fn tui_vis_sync_scope_trail(v: const kometa_ipc::DaemonVisPacket&) {
    let n = clamp(v.scope_len as i64, 2, 64);
    if v.seq != g_vis_scratch.prev_scope_seq {
        if g_vis_scratch.curr_scope_len >= 2 {
            for i in g_vis_scratch.curr_scope_len {
                g_vis_scratch.prev_scope[i] = g_vis_scratch.curr_scope[i];
            }
            g_vis_scratch.prev_scope_len = g_vis_scratch.curr_scope_len;
        }
        for i in n { g_vis_scratch.curr_scope[i] = v.scope_q[i]; }
        g_vis_scratch.curr_scope_len = n;
        g_vis_scratch.prev_scope_seq = v.seq;
    }
}

var g_vis_scratch: VisUiScratch = VisUiScratch { .. };

fn tui_vis_zoom_mul(zoom_gain: u8) -> f64 {
    if zoom_gain == 1 { return 1.5; }
    if zoom_gain == 2 { return 2.0; }
    if zoom_gain >= 3 { return 3.0; }
    return 1.0;
}

fn tui_vis_panel(frame: loon::Frame&, area: loon::Rect, title: const u8[:], is_active: bool, prefer_accent: bool) -> loon::Rect {
    loon::fill(frame, area, tui_deck_style());
    let bst = if is_active {
        tui_cream_style()
    } else if prefer_accent {
        tui_accent_style()
    } else {
        tui_border_idle_style()
    };
    return loon::panel(frame, area, title, bst);
}

fn tui_vis_freq_axis(frame: loon::Frame&, box: loon::Rect, y: i32) {
    guard box.width >= 10 && y >= box.y && y < box.y + box.height else { return; }
    loon::text(frame, box, box.x, y, "20Hz", tui_dim_style());
    var right_limit = box.x + box.width;
    if box.width >= 18 {
        let x20 = box.x + box.width - 5;
        if x20 >= box.x + 5 {
            loon::text(frame, box, x20, y, "20kHz", tui_dim_style());
            right_limit = x20 - 1;
        }
    }
    var cur_end = box.x + 5;
    if box.width >= 30 {
        let x100 = box.x + (box.width * 23) / 100;
        if x100 >= cur_end && x100 + 5 <= right_limit {
            loon::text(frame, box, x100, y, "100Hz", tui_dim_style());
            cur_end = x100 + 6;
        }
        let x1k = box.x + (box.width * 56) / 100;
        if x1k >= cur_end && x1k + 4 <= right_limit {
            loon::text(frame, box, x1k, y, "1kHz", tui_dim_style());
            cur_end = x1k + 5;
        }
        let x10k = box.x + (box.width * 88) / 100;
        if x10k >= cur_end && x10k + 5 <= right_limit {
            loon::text(frame, box, x10k, y, "10kHz", tui_dim_style());
        }
    }
}

fn tui_vis_push_wf(v: const kometa_ipc::DaemonVisPacket&) {
    if v.seq == 0 && g_vis_scratch.wf_len > 0 { return; }
    if v.seq == g_vis_scratch.wf_last_seq && g_vis_scratch.wf_len > 0 { return; }
    let slot = g_vis_scratch.wf_head % VIS_WF_ROWS;
    let base = slot * VIS_WF_COLS;
    let nb = clamp(v.band_count as i64, 1, VIS_WF_COLS);
    for i in VIS_WF_COLS {
        let src = (i * nb) / VIS_WF_COLS;
        g_vis_scratch.wf_bins[base + i] = v.levels_q[src];
    }
    g_vis_scratch.wf_head += 1;
    if g_vis_scratch.wf_len < VIS_WF_ROWS { g_vis_scratch.wf_len += 1; }
    g_vis_scratch.wf_last_seq = v.seq;
}

fn tui_vis_draw_eq_overlay(surf: loon::Surface&, m: const TuiModel&, pw: i32, ph: i32) {
    guard !m.snap.eq_bypass && m.show_spec_eq && pw >= 4 && ph >= 2 else { return; }
    let eq_px = loon::pixel(g_ui_theme.chrome.accent);
    for px in pw {
        if px % 2 != 0 { continue; }
        let ei = clamp((px * (TUI_EQ_CURVE_POINTS - 1)) / max(1, pw - 1), 0, TUI_EQ_CURVE_POINTS - 1);
        let eq_norm = clamp(((m.mag_db[ei] as f64) + 24.0) / 48.0, 0.0, 1.0);
        let eq_y = clamp(ph - 1 - ((eq_norm * (ph - 1) + 0.5) as! i32), 0, ph - 1);
        loon::surface_set(surf, px, eq_y, eq_px);
    }
}

// Widget 0: Spectrum Analyzer (64 log bands, left dB scale, Solid/Gapped/LED/Mirrored).
fn tui_draw_spec_bars(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
    let eq_tag = if !m.snap.eq_bypass && m.show_spec_eq { " | +EQ" } else { "" };
    let box = tui_vis_panel(frame, area, str(" Spectrum Analyzer (64 Log Bands | Tap:", tap, eq_tag, ") "), is_active, true);
    guard box.width >= 4 && box.height >= 2 else { return; }

    let has_axis = box.height >= 3;
    let spec_h = if has_axis { box.height - 1 } else { box.height };
    let has_db = box.width >= 18 && spec_h >= 2;
    let scale_w: i32 = if has_db { 4 } else { 0 };
    let spec_area = loon::Rect { box.x + scale_w, box.y, max(2, box.width - scale_w), spec_h };

    if has_db {
        loon::text(frame, box, box.x, box.y, "  0", tui_dim_style());
        if spec_h >= 7 {
            loon::text(frame, box, box.x, box.y + spec_h / 3, "-20", tui_dim_style());
            loon::text(frame, box, box.x, box.y + (2 * spec_h) / 3, "-40", tui_dim_style());
        }
        loon::text(frame, box, box.x, box.y + spec_h - 1, "-60", tui_dim_style());
    }

    let sw, sh = loon::surface_size_for(spec_area, loon::SurfaceMode.HalfBlock);
    if loon::surface_begin(g_vis_surface, sw, sh) {
        loon::surface_clear(g_vis_surface, tui_theme_surface_bg(g_ui_theme.chrome));
        let pw = g_vis_surface.width;
        let ph = g_vis_surface.height;
        let n_bands = clamp(m.vis.band_count as i64, 1, 64);
        let style_m = node.surface_mode % 4;
        let zoom = tui_vis_zoom_mul(node.zoom_gain);
        let corr_t = tui_vis_corr_norm(m.vis);

        tui_vis_draw_eq_overlay(g_vis_surface, m, pw, ph);
        for px in pw {
            if style_m == 1 && pw >= 24 && (px % 2 == 1) { continue; }
            let bi = clamp((px * n_bands) / max(1, pw), 0, n_bands - 1);
            let lvl = clamp((m.vis.levels_q[bi] / 255.0) * zoom, 0.0, 1.0);
            let pk = clamp((m.vis.peaks_q[bi] / 255.0) * zoom, 0.0, 1.0);
            if style_m == 3 {
                let half = max(1, ph / 2);
                let arm = clamp((lvl * half + 0.5) as! i32, 0, half);
                let cy = ph / 2;
                for dy in arm {
                    let c = tui_theme_sample_band(pal, (dy * 1.0) / max(1, half - 1), bi, n_bands, corr_t);
                    if cy - 1 - dy >= 0 { loon::surface_set(g_vis_surface, px, cy - 1 - dy, c); }
                    if cy + dy < ph { loon::surface_set(g_vis_surface, px, cy + dy, c); }
                }
            } else {
                let bar_h = clamp((lvl * ph + 0.5) as! i32, 0, ph);
                for dy in bar_h {
                    if style_m == 2 && ph >= 8 && (dy % 3 == 2) { continue; }
                    let py = ph - 1 - dy;
                    let c = tui_theme_sample_band(pal, (dy * 1.0) / max(1, ph - 1), bi, n_bands, corr_t);
                    loon::surface_set(g_vis_surface, px, py, c);
                }
                if pk > 0.02 {
                    let raw_pk_y = clamp(ph - 1 - ((pk * (ph - 1) + 0.5) as! i32), 0, ph - 1);
                    let pk_y = min(raw_pk_y, max(0, ph - bar_h));
                    loon::surface_set(g_vis_surface, px, pk_y, loon::pixel(pal.peak_rgb));
                }
            }
        }
        loon::render_surface(frame, spec_area, g_vis_surface, loon::SurfaceMode.HalfBlock);
    }
    if has_axis { tui_vis_freq_axis(frame, loon::Rect { spec_area.x, box.y + spec_h, spec_area.width, 1 }, box.y + spec_h); }
}

// Widget 1: Stereo Spectrum (L/R or Mid/Side split).
fn tui_draw_spec_stereo(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let ms_mode = (node.surface_mode % 2) == 1;
    let title = if ms_mode { " Stereo Spectrum [M/S] " } else { " Stereo Spectrum [L/R] " };
    let box = tui_vis_panel(frame, area, title, is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }

    let has_axis = box.height >= 3;
    let plot_h = if has_axis { box.height - 1 } else { box.height };
    let plot_area = loon::Rect { box.x, box.y, box.width, plot_h };
    let sw, sh = loon::surface_size_for(plot_area, loon::SurfaceMode.HalfBlock);
    if loon::surface_begin(g_vis_surface, sw, sh) {
        loon::surface_clear(g_vis_surface, tui_theme_surface_bg(g_ui_theme.chrome));
        let pw = g_vis_surface.width;
        let ph = g_vis_surface.height;
        let cy = ph / 2;
        let top_rows = max(0, cy);
        let bot_rows = max(0, ph - cy - 1);
        let n_bands = clamp(m.vis.band_count as i64, 1, 64);
        let zoom = tui_vis_zoom_mul(node.zoom_gain);
        let corr_t = tui_vis_corr_norm(m.vis);
        let top_ph = if ms_mode { 1.0 } else { corr_t };
        let bot_ph = if ms_mode { 0.0 } else { corr_t };
        let base_c = loon::pixel(g_ui_theme.chrome.border_idle);
        for px in pw {
            let bi = clamp((px * n_bands) / max(1, pw), 0, n_bands - 1);
            let q0 = if ms_mode { m.vis.levels_mid_q[bi] } else { m.vis.levels_l_q[bi] };
            let q1 = if ms_mode { m.vis.levels_side_q[bi] } else { m.vis.levels_r_q[bi] };
            let l0 = clamp((q0 / 255.0) * zoom, 0.0, 1.0);
            let l1 = clamp((q1 / 255.0) * zoom, 0.0, 1.0);
            let h0 = clamp((l0 * top_rows + 0.5) as! i32, 0, top_rows);
            let h1 = clamp((l1 * bot_rows + 0.5) as! i32, 0, bot_rows);
            loon::surface_set(g_vis_surface, px, cy, base_c);
            for dy in h0 {
                let norm = (dy * 1.0) / max(1, top_rows - 1);
                loon::surface_set(g_vis_surface, px, cy - 1 - dy, tui_theme_sample_band(pal, norm, bi, n_bands, top_ph));
            }
            for dy in h1 {
                let norm = (dy * 1.0) / max(1, bot_rows - 1);
                loon::surface_set(g_vis_surface, px, cy + 1 + dy, tui_theme_sample_band(pal, norm, bi, n_bands, bot_ph));
            }
        }
        loon::render_surface(frame, plot_area, g_vis_surface, loon::SurfaceMode.HalfBlock);
    }
    if box.width >= 10 && plot_h >= 2 {
        loon::text(frame, plot_area, plot_area.x, plot_area.y, if ms_mode { "M" } else { "L" }, tui_accent_style());
        loon::text(frame, plot_area, plot_area.x, plot_area.y + plot_h - 1, if ms_mode { "S" } else { "R" }, tui_amber_style());
    }
    if has_axis { tui_vis_freq_axis(frame, loon::Rect { box.x, box.y + plot_h, box.width, 1 }, box.y + plot_h); }
}

fn tui_vis_canvas_style(rgb_hex: u32, fallback: loon::Style) -> loon::Style {
    if g_ui_theme.chrome.use_terminal_palette { return fallback; }
    return loon::Style { fg: loon::rgb(rgb_hex), bg: g_ui_styles.deck.bg, .. };
}

fn tui_vis_canvas_style_px(px: loon::Pixel, fallback: loon::Style) -> loon::Style {
    if g_ui_theme.chrome.use_terminal_palette { return fallback; }
    return loon::Style { fg: loon::pixel_color(px), bg: g_ui_styles.deck.bg, .. };
}

inline fn tui_vis_corr_norm(v: const kometa_ipc::DaemonVisPacket&) -> f64 {
    let c = if kometa_dsp::dsp_is_finite_f32(v.correlation) { clamp(v.correlation as f64, -1.0, 1.0) } else { 0.0 };
    return (c + 1.0) * 0.5;
}

// Widget 2: Braille Spectrum Curve + Peak Trace.
fn tui_draw_spec_curve(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let box = tui_vis_panel(frame, area, " Spectrum Curve ", is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }
    let has_axis = box.height >= 3;
    let plot_h = if has_axis { box.height - 1 } else { box.height };
    let plot_area = loon::Rect { box.x, box.y, box.width, plot_h };
    let n = clamp(m.vis.band_count as i64, 2, 64);
    let zoom = tui_vis_zoom_mul(node.zoom_gain);
    let bounds = loon::PlotBounds { x_min: 0.0, x_max: (n - 1) * 1.0, y_min: 0.0, y_max: 1.05 };
    if loon::canvas_begin(g_scope_canvas, plot_area.width, plot_area.height, bounds, loon::Marker.Braille) {
        let pk_st = tui_vis_canvas_style(pal.peak_rgb, tui_warn_style());
        for i in (n - 1) {
            let p0 = clamp((m.vis.peaks_q[i] / 255.0) * zoom, 0.0, 1.0);
            let p1 = clamp((m.vis.peaks_q[i + 1] / 255.0) * zoom, 0.0, 1.0);
            loon::canvas_line(g_scope_canvas, loon::PlotPoint { i, p0 }, loon::PlotPoint { i + 1, p1 }, pk_st);
        }
        loon::render_canvas(frame, plot_area, g_scope_canvas);
        loon::canvas_clear(g_scope_canvas);
        let corr_t = tui_vis_corr_norm(m.vis);
        for i in (n - 1) {
            let y0 = clamp((m.vis.levels_q[i] / 255.0) * zoom, 0.0, 1.0);
            let y1 = clamp((m.vis.levels_q[i + 1] / 255.0) * zoom, 0.0, 1.0);
            let c_px = tui_theme_sample_band(pal, max(y0, y1), i, n, corr_t);
            let seg_st = if g_ui_theme.chrome.use_terminal_palette {
                tui_accent_style()
            } else {
                loon::Style { fg: loon::pixel_color(c_px), bg: g_ui_styles.deck.bg, .. }
            };
            loon::canvas_line(g_scope_canvas, loon::PlotPoint { i, y0 }, loon::PlotPoint { i + 1, y1 }, seg_st);
        }
        loon::render_canvas(frame, plot_area, g_scope_canvas);
    }
    if has_axis { tui_vis_freq_axis(frame, loon::Rect { box.x, box.y + plot_h, box.width, 1 }, box.y + plot_h); }
}

// Widget 3: Spectrogram Waterfall (UI-thread history ring).
fn tui_draw_waterfall(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    tui_vis_push_wf(m.vis);
    let box = tui_vis_panel(frame, area, " Spectrogram Waterfall ", is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }
    let has_axis = box.height >= 3;
    let plot_h = if has_axis { box.height - 1 } else { box.height };
    let plot_area = loon::Rect { box.x, box.y, box.width, plot_h };
    let sw, sh = loon::surface_size_for(plot_area, loon::SurfaceMode.HalfBlock);
    if loon::surface_begin(g_vis_surface, sw, sh) {
        loon::surface_clear(g_vis_surface, tui_theme_surface_bg(g_ui_theme.chrome));
        let pw = g_vis_surface.width;
        let ph = g_vis_surface.height;
        let zoom = tui_vis_zoom_mul(node.zoom_gain);
        let corr_t = tui_vis_corr_norm(m.vis);
        let rows = min(g_vis_scratch.wf_len, ph);
        for ry in rows {
            let slot = (g_vis_scratch.wf_head - 1 - ry) % VIS_WF_ROWS;
            let base = slot * VIS_WF_COLS;
            let py = if (node.surface_mode % 2) == 0 { (ry as i32) } else { ph - 1 - (ry as i32) };
            let age_t = if rows > 1 { 1.0 - (ry * 1.0) / ((rows - 1) * 1.0) } else { 1.0 };
            for px in pw {
                let bi = clamp((px * VIS_WF_COLS) / max(1, pw), 0, VIS_WF_COLS - 1);
                let lvl = clamp((g_vis_scratch.wf_bins[base + bi] / 255.0) * zoom, 0.0, 1.0);
                if lvl > 0.03 {
                    loon::surface_set(g_vis_surface, px, py, tui_theme_sample_band(pal, lvl, bi, VIS_WF_COLS, corr_t, age_t));
                }
            }
        }
        loon::render_surface(frame, plot_area, g_vis_surface, loon::SurfaceMode.HalfBlock);
    }
    if has_axis { tui_vis_freq_axis(frame, loon::Rect { box.x, box.y + plot_h, box.width, 1 }, box.y + plot_h); }
}

// Widget 4: Radial Polar Spectrum.
fn tui_draw_radial_spec(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let box = tui_vis_panel(frame, area, " Radial Spectrum ", is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }
    let asp = (box.width * 0.5) / max(1.0, box.height * 1.0);
    let hx = max(1.05, asp * 1.05);
    let hy = max(1.05, 1.05 / max(0.25, asp));
    let bounds = loon::PlotBounds { x_min: -hx, x_max: hx, y_min: -hy, y_max: hy };
    guard loon::canvas_begin(g_scope_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    let beat = (m.vis.beat_pulse as f64) / 255.0;
    let r_inner = 0.24 + 0.12 * beat;
    loon::canvas_circle(g_scope_canvas, loon::PlotPoint { 0.0, 0.0 }, r_inner, tui_dim_style());
    loon::render_canvas(frame, box, g_scope_canvas);
    loon::canvas_clear(g_scope_canvas);

    let n_bands = clamp(m.vis.band_count as i64, 4, 64);
    let zoom = tui_vis_zoom_mul(node.zoom_gain);
    let corr_t = tui_vis_corr_norm(m.vis);
    for i in n_bands {
        let th = ((i * 1.0) / n_bands) * kometa_dsp::DSP_TAU - kometa_dsp::DSP_HALF_PI;
        let lvl = clamp((m.vis.levels_q[i] / 255.0) * zoom, 0.0, 1.0);
        let r_out = r_inner + lvl * 0.68;
        let cx = kometa_dsp::dsp_cos(th);
        let sy = kometa_dsp::dsp_sin(th);
        let c_px = tui_theme_sample_band(pal, lvl, i, n_bands, corr_t);
        let st = if g_ui_theme.chrome.use_terminal_palette {
            tui_accent_style()
        } else {
            loon::Style { fg: loon::pixel_color(c_px), bg: g_ui_styles.deck.bg, .. }
        };
        loon::canvas_line(g_scope_canvas, loon::PlotPoint { r_inner * cx, r_inner * sy }, loon::PlotPoint { r_out * cx, r_out * sy }, st);
    }
    loon::render_canvas(frame, box, g_scope_canvas);
}

// Widget 5: 1/3-Octave Discrete LED Blocks.
fn tui_draw_octave_blocks(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let box = tui_vis_panel(frame, area, " 1/3-Octave Blocks ", is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }
    let has_axis = box.height >= 3;
    let plot_h = if has_axis { box.height - 1 } else { box.height };
    let plot_area = loon::Rect { box.x, box.y, box.width, plot_h };
    let sw, sh = loon::surface_size_for(plot_area, loon::SurfaceMode.HalfBlock);
    if loon::surface_begin(g_vis_surface, sw, sh) {
        loon::surface_clear(g_vis_surface, tui_theme_surface_bg(g_ui_theme.chrome));
        let pw = g_vis_surface.width;
        let ph = g_vis_surface.height;
        let cols = clamp(pw / 2, 1, 31);
        let step_px = max(1, pw / cols);
        let bar_w = max(1, step_px - 1);
        let zoom = tui_vis_zoom_mul(node.zoom_gain);
        let corr_t = tui_vis_corr_norm(m.vis);
        let nb = clamp(m.vis.band_count as i64, 1, 64);

        for ci in cols {
            let b0 = (ci * nb) / cols;
            let b1 = max(b0 + 1, ((ci + 1) * nb) / cols);
            var sum_v: i64 = 0;
            var max_p: i64 = 0;
            for bi in b0..b1 {
                sum_v += m.vis.levels_q[bi];
                if m.vis.peaks_q[bi] > max_p { max_p = m.vis.peaks_q[bi]; }
            }
            let lvl = clamp(((sum_v * 1.0) / ((b1 - b0) * 255.0)) * zoom, 0.0, 1.0);
            let pk = clamp(((max_p * 1.0) / 255.0) * zoom, 0.0, 1.0);
            let bar_h = clamp((lvl * ph + 0.5) as! i32, 0, ph);
            let x0 = ci * step_px;
            for dy in bar_h {
                if ph >= 6 && (dy % 2 == 1) { continue; }
                let py = ph - 1 - dy;
                let c = tui_theme_sample_band(pal, (dy * 1.0) / max(1, ph - 1), ci, cols, corr_t);
                for dx in bar_w {
                    if x0 + dx < pw { loon::surface_set(g_vis_surface, x0 + dx, py, c); }
                }
            }
            if pk > 0.03 {
                let pk_y = clamp(ph - 1 - ((pk * (ph - 1) + 0.5) as! i32), 0, ph - 1);
                for dx in bar_w {
                    if x0 + dx < pw { loon::surface_set(g_vis_surface, x0 + dx, pk_y, loon::pixel(pal.peak_rgb)); }
                }
            }
        }
        loon::render_surface(frame, plot_area, g_vis_surface, loon::SurfaceMode.HalfBlock);
    }
    if has_axis { tui_vis_freq_axis(frame, loon::Rect { box.x, box.y + plot_h, box.width, 1 }, box.y + plot_h); }
}

// Widget 6: Triggered Oscilloscope (auto-gain, zero line, stereo L/R, trail).
fn tui_draw_oscilloscope(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let n = clamp(m.vis.scope_len as i64, 2, 64);
    tui_vis_sync_scope_trail(m.vis);
    var max_abs: i64 = 0;
    var has_r = false;
    for i in n {
        let al = abs(m.vis.scope_q[i] as i64);
        let ar = abs(m.vis.scope_r_q[i] as i64);
        if al > max_abs { max_abs = al; }
        if ar > max_abs { max_abs = ar; }
        if ar > 0 { has_r = true; }
    }
    let zoom = tui_vis_zoom_mul(node.zoom_gain);
    let auto_g = if max_abs >= 2 { clamp((0.88 * 127.0) / (max_abs * 1.0), 1.0, 8.0) } else { 1.0 };
    let gain = auto_g * zoom;
    let box = tui_vis_panel(frame, area, " Triggered Oscilloscope ", is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }

    let bounds = loon::PlotBounds { x_min: 0.0, x_max: (n - 1) * 1.0, y_min: -1.0, y_max: 1.0 };
    guard loon::canvas_begin(g_scope_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    loon::canvas_line(g_scope_canvas, loon::PlotPoint { 0.0, 0.0 }, loon::PlotPoint { (n - 1) * 1.0, 0.0 }, tui_border_idle_style());
    let corr_t = tui_vis_corr_norm(m.vis);
    if g_vis_scratch.prev_scope_len >= 2 && g_vis_scratch.prev_scope_len == n {
        let tr_st = if pal.color_mode == VisColorMode.TrailAge || pal.color_mode == VisColorMode.StereoPhase || pal.color_mode == VisColorMode.Mono {
            let tm = if pal.color_mode == VisColorMode.Mono { VisColorMode.Mono } else { VisColorMode.TrailAge };
            tui_vis_canvas_style_px(tui_theme_sample(pal, 0.25, tm), tui_dim_style())
        } else {
            tui_vis_canvas_style(pal.trail_rgb, tui_dim_style())
        };
        for i in (n - 1) {
            let ty0 = clamp((g_vis_scratch.prev_scope[i] / 127.0) * gain, -1.0, 1.0);
            let ty1 = clamp((g_vis_scratch.prev_scope[i + 1] / 127.0) * gain, -1.0, 1.0);
            loon::canvas_line(g_scope_canvas, loon::PlotPoint { i, ty0 }, loon::PlotPoint { i + 1, ty1 }, tr_st);
        }
    }
    loon::render_canvas(frame, box, g_scope_canvas);
    loon::canvas_clear(g_scope_canvas);

    let r_st = if pal.color_mode == VisColorMode.TrailAge {
        tui_vis_canvas_style_px(tui_theme_sample(pal, 0.70, VisColorMode.TrailAge), tui_amber_style())
    } else if pal.color_mode == VisColorMode.StereoPhase {
        tui_vis_canvas_style_px(tui_theme_sample(pal, clamp(corr_t - 0.25, 0.0, 1.0), VisColorMode.StereoPhase), tui_amber_style())
    } else if pal.color_mode == VisColorMode.Mono {
        tui_vis_canvas_style_px(tui_theme_sample(pal, 0.65, VisColorMode.Mono), tui_amber_style())
    } else {
        tui_vis_canvas_style(pal.peak_rgb, tui_amber_style())
    };
    if has_r {
        for i in (n - 1) {
            let ry0 = clamp((m.vis.scope_r_q[i] / 127.0) * gain, -1.0, 1.0);
            let ry1 = clamp((m.vis.scope_r_q[i + 1] / 127.0) * gain, -1.0, 1.0);
            loon::canvas_line(g_scope_canvas, loon::PlotPoint { i, ry0 }, loon::PlotPoint { i + 1, ry1 }, r_st);
        }
    }
    let l_st = if pal.color_mode == VisColorMode.TrailAge || pal.color_mode == VisColorMode.Mono {
        tui_vis_canvas_style_px(tui_theme_sample(pal, 1.0, pal.color_mode), tui_ok_style())
    } else if pal.color_mode == VisColorMode.StereoPhase {
        tui_vis_canvas_style_px(tui_theme_sample(pal, corr_t, VisColorMode.StereoPhase), tui_ok_style())
    } else {
        tui_vis_canvas_style(g_ui_theme.chrome.ok, tui_ok_style())
    };
    for i in (n - 1) {
        let y0 = clamp((m.vis.scope_q[i] / 127.0) * gain, -1.0, 1.0);
        let y1 = clamp((m.vis.scope_q[i + 1] / 127.0) * gain, -1.0, 1.0);
        loon::canvas_line(g_scope_canvas, loon::PlotPoint { i, y0 }, loon::PlotPoint { i + 1, y1 }, l_st);
    }
    loon::render_canvas(frame, box, g_scope_canvas);
}

// Widget 7: Rolling RGB Waveform (from 128-slot `wf_min`/`wf_max`/`wf_band_rgb`).
fn tui_draw_rolling_wave(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let box = tui_vis_panel(frame, area, " Rolling Waveform ", is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }
    let sw, sh = loon::surface_size_for(box, loon::SurfaceMode.HalfBlock);
    guard loon::surface_begin(g_vis_surface, sw, sh) else { return; }
    loon::surface_clear(g_vis_surface, tui_theme_surface_bg(g_ui_theme.chrome));
    let pw = g_vis_surface.width;
    let ph = g_vis_surface.height;
    let cy = ph / 2;
    let zoom = tui_vis_zoom_mul(node.zoom_gain);
    let hlen = m.vis_hist_len;

    for px in pw {
        var lo_v:  f64 = 0.0;
        var hi_v:  f64 = 0.0;
        var rgb_v: u32 = 0;
        if hlen > 0 {
            let age = ((pw - 1 - px) * hlen) / max(1, pw);
            let slot = (m.vis_hist_head - 1 - min(age, hlen - 1)) % 128;
            lo_v = m.wf_min[slot] / 127.0;
            hi_v = m.wf_max[slot] / 127.0;
            rgb_v = m.wf_band_rgb[slot];
        } else {
            let si = clamp((px * clamp(m.vis.scope_len as i64, 1, 64)) / max(1, pw), 0, 63);
            let sv = (m.vis.scope_q[si] as f64) / 127.0;
            lo_v = -abs(sv);
            hi_v = abs(sv);
        }
        let y_top = clamp(cy - ((clamp(hi_v * zoom, -1.0, 1.0) * (ph * 0.48)) as! i32), 0, ph - 1);
        let y_bot = clamp(cy - ((clamp(lo_v * zoom, -1.0, 1.0) * (ph * 0.48)) as! i32), 0, ph - 1);
        let c = if rgb_v != 0 && !g_ui_theme.chrome.use_terminal_palette && pal.color_mode == VisColorMode.Amplitude {
            loon::pixel(rgb_v)
        } else if pal.color_mode == VisColorMode.TrailAge {
            tui_theme_sample(pal, (px * 1.0) / max(1, pw - 1), VisColorMode.TrailAge)
        } else if pal.color_mode == VisColorMode.StereoPhase {
            tui_theme_sample(pal, tui_vis_corr_norm(m.vis), VisColorMode.StereoPhase)
        } else {
            tui_theme_sample(pal, clamp(max(abs(lo_v), abs(hi_v)) * zoom, 0.0, 1.0), pal.color_mode)
        };
        let y0 = min(y_top, y_bot);
        let y1 = max(y_top, y_bot);
        for py in y0..(y1 + 1) { loon::surface_set(g_vis_surface, px, py, c); }
    }
    loon::render_surface(frame, box, g_vis_surface, loon::SurfaceMode.HalfBlock);
}

// Widget 8: Lissajous Goniometer (`x_scale = 0.5` cell aspect correction, auto-gain, L/R/M labels).
fn tui_draw_goniometer(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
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
    let box = tui_vis_panel(frame, area, xfade_lbl[..], is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }

    let x_scale: f64 = 0.5;
    let asp = (box.width * x_scale) / max(1.0, box.height * 1.0);
    let hx = max(1.0, asp);
    let hy = max(1.0, 1.0 / max(0.25, asp));
    let bounds = loon::PlotBounds { x_min: -hx, x_max: hx, y_min: -hy, y_max: hy };
    guard loon::canvas_begin(g_gonio_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    let ax_st = tui_border_idle_style();
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.9, -0.9 }, loon::PlotPoint { 0.9, 0.9 }, ax_st);
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.9, 0.9 }, loon::PlotPoint { 0.9, -0.9 }, ax_st);
    loon::render_canvas(frame, box, g_gonio_canvas);
    loon::canvas_clear(g_gonio_canvas);

    var max_xy: i64 = 0;
    let gn0 = clamp(m.vis.gonio_len as i64, 0, TUI_GONIO_FRAME_PTS);
    for i in gn0 {
        let ax = abs(m.vis.gonio_x[i] as i64);
        let ay = abs(m.vis.gonio_y[i] as i64);
        if ax > max_xy { max_xy = ax; }
        if ay > max_xy { max_xy = ay; }
    }
    let gain = (if max_xy >= 2 { clamp((0.85 * 127.0) / (max_xy * 1.0), 1.0, 6.0) } else { 1.0 }) * tui_vis_zoom_mul(node.zoom_gain);
    let corr_t = tui_vis_corr_norm(m.vis);
    let count = min(m.gonio_hist_head, TUI_GONIO_TRAIL_FRAMES);
    if count > 0 {
        for age_rev in count {
            let age = (count - 1) - age_rev;
            let slot = (m.gonio_hist_head - 1 - age) % TUI_GONIO_TRAIL_FRAMES;
            let base = slot * TUI_GONIO_FRAME_PTS;
            let gn = clamp(m.gonio_hist_len[slot] as i64, 0, TUI_GONIO_FRAME_PTS);
            let age_t = if count > 1 { 1.0 - (age * 1.0) / ((count - 1) * 1.0) } else { 1.0 };
            let pst = if age == 0 && (m.clip_hold_l > 0 || m.clip_hold_r > 0) {
                tui_magenta_style()
            } else if pal.color_mode == VisColorMode.TrailAge || pal.color_mode == VisColorMode.Mono {
                tui_vis_canvas_style_px(tui_theme_sample(pal, age_t, pal.color_mode), if age == 0 { tui_accent_style() } else { tui_dim_style() })
            } else if pal.color_mode == VisColorMode.StereoPhase {
                if age <= 2 {
                    tui_vis_canvas_style_px(tui_theme_sample(pal, corr_t, VisColorMode.StereoPhase), tui_accent_style())
                } else {
                    tui_vis_canvas_style_px(tui_theme_sample(pal, age_t, VisColorMode.TrailAge), tui_dim_style())
                }
            } else if age == 0 {
                tui_accent_style()
            } else if age <= 2 {
                tui_vis_canvas_style(pal.peak_rgb, tui_warn_style())
            } else {
                tui_vis_canvas_style(pal.trail_rgb, tui_dim_style())
            };
            for i in gn {
                let px = clamp((m.gonio_hist_x[base + i] / 127.0) * gain, -1.0, 1.0);
                let py = clamp((m.gonio_hist_y[base + i] / 127.0) * gain, -1.0, 1.0);
                loon::canvas_point(g_gonio_canvas, loon::PlotPoint { px, py }, pst);
            }
        }
    } else {
        let cur_st = if pal.color_mode == VisColorMode.StereoPhase || pal.color_mode == VisColorMode.TrailAge || pal.color_mode == VisColorMode.Mono {
            let st_t = if pal.color_mode == VisColorMode.StereoPhase { corr_t } else { 1.0 };
            tui_vis_canvas_style_px(tui_theme_sample(pal, st_t, pal.color_mode), tui_accent_style())
        } else {
            tui_accent_style()
        };
        for i in gn0 {
            let px = clamp((m.vis.gonio_x[i] / 127.0) * gain, -1.0, 1.0);
            let py = clamp((m.vis.gonio_y[i] / 127.0) * gain, -1.0, 1.0);
            loon::canvas_point(g_gonio_canvas, loon::PlotPoint { px, py }, cur_st);
        }
    }
    loon::render_canvas(frame, box, g_gonio_canvas);

    loon::text(frame, box, box.x, box.y, "L", tui_dim_style());
    loon::text(frame, box, box.x + box.width / 2, box.y, "M", tui_dim_style());
    loon::text(frame, box, box.x + box.width - 1, box.y, "R", tui_dim_style());
}

// Widget 9: Phase Radar (polar correlation & stereo spread).
fn tui_draw_phase_radar(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let box = tui_vis_panel(frame, area, " Phase Radar ", is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }
    let asp = (box.width * 0.5) / max(1.0, box.height * 1.0);
    let hx = max(1.05, asp * 1.05);
    let hy = max(1.05, 1.05 / max(0.25, asp));
    let bounds = loon::PlotBounds { x_min: -hx, x_max: hx, y_min: -hy, y_max: hy };
    guard loon::canvas_begin(g_gonio_canvas, box.width, box.height, bounds, loon::Marker.Braille) else { return; }

    let ring_st = tui_border_idle_style();
    loon::canvas_circle(g_gonio_canvas, loon::PlotPoint { 0.0, 0.0 }, 0.92, ring_st);
    loon::canvas_circle(g_gonio_canvas, loon::PlotPoint { 0.0, 0.0 }, 0.48, ring_st);
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { -0.92, 0.0 }, loon::PlotPoint { 0.92, 0.0 }, ring_st);
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { 0.0, -0.92 }, loon::PlotPoint { 0.0, 0.92 }, ring_st);
    loon::render_canvas(frame, box, g_gonio_canvas);
    loon::canvas_clear(g_gonio_canvas);

    let zoom = tui_vis_zoom_mul(node.zoom_gain);
    let gn = clamp(m.vis.gonio_len as i64, 0, TUI_GONIO_FRAME_PTS);
    let bal = clamp(m.vis.balance as f64, -1.0, 1.0);
    let corr = clamp(m.vis.correlation as f64, -1.0, 1.0);
    let corr_t = tui_vis_corr_norm(m.vis);
    let dot_st = if pal.color_mode == VisColorMode.StereoPhase || pal.color_mode == VisColorMode.TrailAge || pal.color_mode == VisColorMode.Mono {
        tui_vis_canvas_style_px(tui_theme_sample(pal, corr_t, pal.color_mode), tui_accent_style())
    } else {
        tui_vis_canvas_style(pal.peak_rgb, tui_accent_style())
    };
    for i in gn {
        let px = clamp((m.vis.gonio_x[i] / 127.0) * zoom, -0.95, 0.95);
        let py = clamp((m.vis.gonio_y[i] / 127.0) * zoom, -0.95, 0.95);
        loon::canvas_point(g_gonio_canvas, loon::PlotPoint { px, py }, dot_st);
    }
    let vec_fb = if corr < -0.05 { tui_magenta_style() } else { tui_ok_style() };
    let vec_st = if pal.color_mode == VisColorMode.StereoPhase || pal.color_mode == VisColorMode.Mono {
        tui_vis_canvas_style_px(tui_theme_sample(pal, corr_t, pal.color_mode), vec_fb)
    } else {
        vec_fb
    };
    loon::canvas_line(g_gonio_canvas, loon::PlotPoint { 0.0, 0.0 }, loon::PlotPoint { bal * 0.85, corr * 0.85 }, vec_st);
    loon::render_canvas(frame, box, g_gonio_canvas);
    if box.width >= 10 {
        loon::text(frame, box, box.x, box.y, "L", tui_dim_style());
        loon::text(frame, box, box.x + box.width - 1, box.y, "R", tui_dim_style());
    }
}

// Widget 10: Meters Tile (stereo VU bars + LUFS-S + Corr + Balance).
fn tui_draw_meters_tile(
    frame:     loon::Frame&,
    area:      loon::Rect,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let box = tui_vis_panel(frame, area, " Meters Tile ", is_active, false);
    guard box.width >= 6 && box.height >= 2 else { return; }
    let v .= m.vis;
    let cl = v.clip_l || m.clip_hold_l > 0;
    let cr = v.clip_r || m.clip_hold_r > 0;
    var lp_s: u8[>..] = [];
    var rp_s: u8[>..] = [];
    var lu_s: u8[>..] = [];
    var cr_s: u8[>..] = [];
    tui_fmt_meter_db(v.l_peak_db, -99.5, lp_s);
    tui_fmt_meter_db(v.r_peak_db, -99.5, rp_s);
    tui_fmt_meter_db(v.lufs_s_db, -69.5, lu_s);
    tui_fmt_signed2(v.correlation, cr_s);

    let bar_w: i32 = if box.width >= 20 { 6 } else { 3 };
    let vu_h = max(1, box.height - (if box.width >= 20 { 1 } else { 0 }));
    let vu_rect = loon::Rect { box.x, box.y, bar_w, vu_h };
    let sw, sh = loon::surface_size_for(vu_rect, loon::SurfaceMode.HalfBlock);
    if loon::surface_begin(g_vu_surface, sw, sh) {
        loon::surface_clear(g_vu_surface, tui_theme_surface_bg(g_ui_theme.chrome));
        let col_w = max(1, (sw - 1) / 2);
        tui_draw_vu_col_on(g_vu_surface, 0, col_w, sh, v.l_rms_db, v.l_peak_db, v.l_hold_db, cl, pal, g_ui_theme.chrome);
        tui_draw_vu_col_on(g_vu_surface, col_w + 1, max(1, sw - col_w - 1), sh, v.r_rms_db, v.r_peak_db, v.r_hold_db, cr, pal, g_ui_theme.chrome);
        loon::render_surface(frame, vu_rect, g_vu_surface, loon::SurfaceMode.HalfBlock);
    }
    let rx = box.x + bar_w + 1;
    if rx < box.x + box.width {
        loon::text(frame, box, rx, box.y, str("L ", lp_s[..]), if cl { tui_clip_style() } else { tui_accent_style() });
        if box.height >= 2 { loon::text(frame, box, rx, box.y + 1, str("R ", rp_s[..]), if cr { tui_clip_style() } else { tui_amber_style() }); }
        if box.height >= 3 { loon::text(frame, box, rx, box.y + 2, str("LUFS:", lu_s[..]), tui_cream_style()); }
        if box.height >= 4 { loon::text(frame, box, rx, box.y + 3, str("Corr:", cr_s[..]), if v.correlation < 0.0 { tui_amber_style() } else { tui_ok_style() }); }
    }
}

// Widget 11: Analog VU Dial (dual or combined needle dial).
fn tui_draw_analog_vu_tile(
    frame:     loon::Frame&,
    area:      loon::Rect,
    m:         const TuiModel&,
    is_active: bool,
) {
    let box = tui_vis_panel(frame, area, " Analog VU ", is_active, false);
    guard box.width >= 6 && box.height >= 2 else { return; }
    let v .= m.vis;
    let cl = v.clip_l || m.clip_hold_l > 0;
    let cr = v.clip_r || m.clip_hold_r > 0;
    if box.height >= 4 && box.width >= 10 {
        let dial_h = if box.height >= 6 { box.height - 1 } else { box.height };
        tui_draw_analog_vu(frame, loon::Rect { box.x, box.y, box.width, dial_h }, v, cl, cr);
        if box.height >= 6 {
            var lp_s: u8[>..] = [];
            var rp_s: u8[>..] = [];
            tui_fmt_meter_db(v.l_peak_db, -99.5, lp_s);
            tui_fmt_meter_db(v.r_peak_db, -99.5, rp_s);
            loon::text(frame, box, box.x, box.y + dial_h, str("L:", lp_s[..], " R:", rp_s[..]), tui_accent_style());
        }
    } else {
        var lp_s: u8[>..] = [];
        tui_fmt_meter_db(max(v.l_peak_db, v.r_peak_db), -99.5, lp_s);
        loon::text(frame, box, box.x, box.y, str("VU ", lp_s[..]), tui_cream_style());
    }
}

// Widget 12: 60s Loudness & Correlation History.
fn tui_draw_loudness_hist(
    frame:     loon::Frame&,
    area:      loon::Rect,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let box = tui_vis_panel(frame, area, " LUFS History ", is_active, false);
    guard box.width >= 6 && box.height >= 2 else { return; }
    let has_foot = box.height >= 3;
    let plot_h = if has_foot { box.height - 1 } else { box.height };
    let plot_area = loon::Rect { box.x, box.y, box.width, plot_h };
    let hlen = clamp(m.vis_hist_len, 0, 128);
    let bounds = loon::PlotBounds { x_min: 0.0, x_max: 127.0, y_min: -60.0, y_max: 0.0 };

    if loon::canvas_begin(g_scope_canvas, plot_area.width, plot_area.height, bounds, loon::Marker.Braille) {
        loon::canvas_line(g_scope_canvas, loon::PlotPoint { 0.0, -14.0 }, loon::PlotPoint { 127.0, -14.0 }, tui_border_idle_style());
        loon::canvas_line(g_scope_canvas, loon::PlotPoint { 0.0, -23.0 }, loon::PlotPoint { 127.0, -23.0 }, tui_border_idle_style());
        loon::render_canvas(frame, plot_area, g_scope_canvas);
        loon::canvas_clear(g_scope_canvas);

        let lufs_st = tui_vis_canvas_style(pal.peak_rgb, tui_accent_style());
        let corr_st = tui_vis_canvas_style(pal.trail_rgb, tui_warn_style());
        if hlen >= 2 {
            var prev_l: f64 = -60.0;
            var prev_c: f64 = -30.0;
            for i in hlen {
                let slot = (m.vis_hist_head - hlen + i) % 128;
                let lx = (128 - hlen + i) as f64;
                let lv = clamp(m.lufs_hist[slot] * 0.1, -60.0, 0.0);
                let cv = clamp((m.corr_hist[slot] * 0.01 + 1.0) * 0.5 * 60.0 - 60.0, -60.0, 0.0);
                if i > 0 {
                    loon::canvas_line(g_scope_canvas, loon::PlotPoint { lx - 1.0, prev_l }, loon::PlotPoint { lx, lv }, lufs_st);
                    loon::canvas_line(g_scope_canvas, loon::PlotPoint { lx - 1.0, prev_c }, loon::PlotPoint { lx, cv }, corr_st);
                }
                prev_l = lv;
                prev_c = cv;
            }
        }
        loon::render_canvas(frame, plot_area, g_scope_canvas);
    }
    if plot_area.width >= 10 {
        loon::text(frame, plot_area, plot_area.x, plot_area.y, "0dB", tui_dim_style());
        if plot_h >= 3 { loon::text(frame, plot_area, plot_area.x, plot_area.y + plot_h - 1, "-60", tui_dim_style()); }
    }
    if has_foot {
        var lu_s: u8[>..] = [];
        var cr_s: u8[>..] = [];
        tui_fmt_meter_db(m.vis.lufs_s_db, -69.5, lu_s);
        tui_fmt_signed2(m.vis.correlation, cr_s);
        loon::text(frame, box, box.x, box.y + plot_h, str("LUFS-S:", lu_s[..], " Corr:", cr_s[..], " (-14 ref)"), tui_dim_style());
    }
}

// Widget 13: Reactive Art (Plasma / Beat Particles / Ripples).
// Widget 13: Reactive Art (Plasma / Beat Particles / Ripples), gated on live playback and audio energy.
fn tui_draw_reactive_art(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    is_active: bool,
) {
    let mode = node.surface_mode % 3;
    let title = if mode == 1 { " Reactive Art [Particles] " } else if mode == 2 { " Reactive Art [Ripples] " } else { " Reactive Art [Plasma] " };
    let box = tui_vis_panel(frame, area, title, is_active, false);
    guard box.width >= 4 && box.height >= 2 else { return; }

    let audio_active = (m.snap.playing && !m.snap.paused) || (!m.snap.playing && m.vis.playing && !m.vis.paused);
    let bass = (m.vis.bass_energy as f64) / 255.0;
    let mid = (m.vis.mid_energy as f64) / 255.0;
    let high = (m.vis.high_energy as f64) / 255.0;
    let beat = (m.vis.beat_pulse as f64) / 255.0;

    let nb = clamp(m.vis.band_count as i64, 1, 64);
    var spec32:   f64[32] = [0.0; 32];
    var wave32:   f64[32] = [0.0; 32];
    var spec_avg: f64     = 0.0;
    for i in 32 {
        let bi = clamp((i * nb) / 32, 0, nb - 1);
        let sv = (m.vis.levels_q[bi] as f64) / 255.0;
        spec32[i] = sv;
        spec_avg += sv;
    }
    spec_avg /= 32.0;
    let sl = clamp(m.vis.scope_len as i64, 1, 64);
    for i in 32 {
        let si = clamp((i * sl) / 32, 0, sl - 1);
        wave32[i] = m.vis.scope_q[si] / 127.0;
    }

    let energy = max(max(bass, mid), max(max(high, beat), spec_avg));
    if !audio_active || energy < 0.02 {
        let idle_msg = if m.snap.paused { "Paused" } else if audio_active { "Silence" } else { "Stopped" };
        if box.width >= (idle_msg.len as i32) {
            let tx = box.x + max(0, (box.width - (idle_msg.len as i32)) / 2);
            loon::text(frame, box, tx, box.y + box.height / 2, idle_msg, tui_dim_style());
        }
        return;
    }

    let sw, sh = loon::surface_size_for(box, loon::SurfaceMode.HalfBlock);
    guard loon::surface_begin(g_vis_surface, sw, sh) else { return; }
    loon::surface_clear(g_vis_surface, tui_theme_surface_bg(g_ui_theme.chrome));

    let pw = g_vis_surface.width;
    let ph = g_vis_surface.height;
    let t = m.vis_tick * 0.14 + bass * 0.9 + beat * 0.45;
    let ct = kometa_dsp::dsp_cos(t * 0.55);
    let st = kometa_dsp::dsp_sin(t * 0.55);
    let zoom = tui_vis_zoom_mul(node.zoom_gain);

    for py in ph {
        let ny = ((py * 2.0) / max(1, ph - 1)) - 1.0;
        for px in pw {
            let nx = ((px * 2.0) / max(1, pw - 1)) - 1.0;
            let r = kometa_dsp::dsp_sqrt(nx * nx + ny * ny);
            let bin_r = clamp((r * 22.0) as! i64, 0, 31);
            let bin_x = clamp(((px * 31) / max(1, pw - 1)) as i64, 0, 31);
            let s_rad = spec32[bin_r];
            let s_col = spec32[bin_x];
            var val: f64 = 0.0;
            if mode == 1 {
                let rx = nx * ct - ny * st;
                let ry = nx * st + ny * ct;
                let spokes = abs(kometa_dsp::dsp_sin(rx * 5.0 + s_rad * 2.2) * kometa_dsp::dsp_cos(ry * 5.0 - s_col * 2.0));
                let ring = clamp(1.0 - abs(r - (0.18 + 0.68 * beat)) * 4.2, 0.0, 1.0);
                let core = clamp(1.0 - r * (3.0 - 1.4 * bass), 0.0, 1.0) * bass;
                val = clamp(ring * (0.25 + 0.75 * beat) + spokes * (s_rad * 0.85 + high * 0.35) + core * 0.9, 0.0, 1.0);
            } else if mode == 2 {
                let r1 = kometa_dsp::dsp_sqrt((nx - 0.35 * bass) * (nx - 0.35 * bass) + ny * ny);
                let r2 = kometa_dsp::dsp_sqrt((nx + 0.35 * mid) * (nx + 0.35 * mid) + ny * ny);
                let ring1 = max(0.0, kometa_dsp::dsp_sin(r1 * (11.0 + 7.0 * bass) - t * 2.4));
                let ring2 = max(0.0, kometa_dsp::dsp_sin(r2 * (11.0 + 7.0 * mid) - t * 2.0));
                let crest = clamp(1.0 - abs(ny - wave32[bin_x] * 0.75) * 6.5, 0.0, 1.0) * s_col;
                val = clamp(((ring1 + ring2) * 0.5) * (s_rad * 0.75 + beat * 0.55) + crest, 0.0, 1.0);
            } else {
                let warp = 1.0 + 1.8 * bass + 1.1 * beat;
                let w1 = kometa_dsp::dsp_sin(nx * (2.6 + 2.4 * bass) + t + s_col * 2.0);
                let w2 = kometa_dsp::dsp_cos(ny * (2.6 + 2.4 * mid) - t * 0.85 + s_rad * 2.0);
                let w3 = kometa_dsp::dsp_sin((nx * w2 - ny * w1) * (1.8 + 1.4 * high) + r * warp - t * 1.1);
                let carrier = clamp((w1 + w2 + w3) / 6.0 + 0.5, 0.0, 1.0);
                let drive = clamp(s_rad * 0.72 + s_col * 0.35 + beat * 0.35 + energy * 0.22, 0.0, 1.25);
                let shaped = clamp((carrier * 1.35 - 0.18) * drive, 0.0, 1.0);
                val = shaped * (0.45 + 0.55 * shaped);
            }
            let intensity = clamp(val * zoom, 0.0, 1.0);
            if intensity > 0.06 {
                let art_t = clamp(intensity * 0.85 + s_rad * 0.25, 0.0, 1.0);
                loon::surface_set(g_vis_surface, px, py, tui_theme_sample(pal, art_t, pal.color_mode));
            }
        }
    }
    loon::render_surface(frame, box, g_vis_surface, loon::SurfaceMode.HalfBlock);
}

fn tui_vis_surface_mode(surface_mode: u8) -> loon::SurfaceMode {
    if surface_mode == 1 { return loon::SurfaceMode.Quadrant; }
    if surface_mode == 2 { return loon::SurfaceMode.Sextant; }
    if surface_mode == 3 { return loon::SurfaceMode.Octant; }
    if surface_mode >= 4 { return loon::SurfaceMode.Braille; }
    return loon::SurfaceMode.HalfBlock;
}

fn tui_draw_empty_slot_hint(
    frame:   loon::Frame&,
    box:     loon::Rect,
    msg_lg:  const u8[:],
    msg_md:  const u8[:],
    msg_sm:  const u8[:],
    dir:     const u8[:],
    sub_msg: const u8[:],
) {
    let msg = if box.width >= (msg_lg.len as i32) + 2 {
        msg_lg
    } else if box.width >= (msg_md.len as i32) + 2 {
        msg_md
    } else {
        msg_sm
    };
    let show_dir = box.height >= 3 && dir.len > 0 && box.width >= 16;
    let show_sub = box.height >= 5 && sub_msg.len > 0 && box.width >= (sub_msg.len as i32) + 2;
    var cy = box.y + box.height / 2;
    if show_dir { cy = max(box.y, cy - 1); }
    let tx = box.x + max(0, (box.width - (msg.len as i32)) / 2);
    loon::text(frame, box, tx, cy, msg, tui_dim_style());
    if show_dir && cy + 1 < box.y + box.height {
        let dir_line = str("Folder: ", dir);
        let max_len = min(dir_line.len, max(0, box.width as i64));
        let shown = dir_line[..max_len];
        let dx = box.x + max(0, (box.width - (shown.len as i32)) / 2);
        loon::text(frame, box, dx, cy + 1, shown, tui_accent_style());
    }
    if show_sub && cy + 2 < box.y + box.height {
        let sx = box.x + max(0, (box.width - (sub_msg.len as i32)) / 2);
        loon::text(frame, box, sx, cy + 2, sub_msg, tui_dim_style());
    }
}

fn tui_draw_wasm_plugin(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    pane_idx:  i64,
    is_active: bool,
) {
    if g_wasm_reg.count <= 0 {
        let box = tui_vis_panel(frame, area, " WASM Plugin ", is_active, false);
        guard box.width >= 6 && box.height >= 1 else { return; }
        let dir = kometa_ipc::ipc_text(g_wasm_reg.last_dir[..], g_wasm_reg.last_dir_len);
        tui_draw_empty_slot_hint(frame, box, "No .wasm plugins in plugins/", "No .wasm plugins", "No wasm", dir, "ABI: kometa_vis_v1 (.wasm)");
        return;
    }
    let cnt = g_wasm_reg.count;
    let pidx = ((node.plugin_idx % cnt) + cnt) % cnt;
    let p_name = vis_plugin_entry_name(g_wasm_reg.entries[pidx]);
    let title = str(" WASM: ", p_name, " ");
    let box = tui_vis_panel(frame, area, title[..], is_active, false);
    guard box.width >= 4 && box.height >= 1 else { return; }

    let slot_idx, ok_slot = vis_plugin_acquire_slot(g_wasm_pool, pane_idx, pidx as! i16);
    if !ok_slot {
        let busy = if box.width >= 26 { "Max 4 active WASM panes" } else { "4/4 WASM busy" };
        let tx = box.x + max(0, (box.width - (busy.len as i32)) / 2);
        loon::text(frame, box, tx, box.y + box.height / 2, busy, tui_warn_style());
        return;
    }

    let audio_active = (m.snap.playing && !m.snap.paused) || (!m.snap.playing && m.vis.playing && !m.vis.paused);
    let slot .= g_wasm_pool.slots[slot_idx];
    var dt_ms: f32 = 0.0;
    if audio_active {
        if slot.last_tick == 0 {
            dt_ms = 33.333;
            slot.last_tick = max(1, m.vis_tick);
        } else if m.vis_tick > slot.last_tick {
            dt_ms = clamp((m.vis_tick - slot.last_tick) as f32 * 33.333, 1.0, 250.0);
            slot.last_tick = m.vis_tick;
        } else if m.vis_tick == 0 {
            dt_ms = 16.667;
        }
    }
    slot.time_sec += dt_ms * 0.001;

    let smode = tui_vis_surface_mode(node.surface_mode);
    let sw, sh = loon::surface_size_for(box, smode);
    let ok_r = vis_plugin_render_slot(
        g_wasm_pool, g_wasm_reg, slot_idx, pidx as! i16, max(1, sw), max(1, sh),
        dt_ms, slot.time_sec, m.vis, audio_active, g_ui_theme.chrome, pal, g_vis_surface,
    );
    if !ok_r {
        let err = if slot.fault_len > 0 { kometa_ipc::ipc_text(slot.fault_msg[..], slot.fault_len) } else { "fault" };
        let msg = str("WASM FAULT: ", err);
        let tx = box.x + max(0, (box.width - (msg.len as i32)) / 2);
        let ty = box.y + box.height / 2;
        loon::text(frame, box, tx, ty, msg[..], tui_clip_style());
        if box.height >= 3 && box.width >= 24 {
            let hint = "Press ( ) or [w] Pick";
            let hx = box.x + max(0, (box.width - (hint.len as i32)) / 2);
            loon::text(frame, box, hx, min(box.y + box.height - 1, ty + 1), hint, tui_dim_style());
        }
        return;
    }
    loon::render_surface(frame, box, g_vis_surface, smode);
}

// Dispatches rendering for all 15 built-in Visualizer widgets, WASM plugins, and MilkDrop 1.x presets.
fn tui_draw_vis_widget(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         TuiModel&,
    is_active: bool,
    pane_idx:  i64 = 0,
) {
    guard area.width > 0 && area.height > 0 else { return; }
    tui_theme_sync_ui(m);
    let pal = tui_vis_node_palette(m, node);
    match node.widget {
        SpecBars => { tui_draw_spec_bars(frame, area, node, m, pal, is_active); },
        SpecStereo => { tui_draw_spec_stereo(frame, area, node, m, pal, is_active); },
        SpecCurve => { tui_draw_spec_curve(frame, area, node, m, pal, is_active); },
        Waterfall => { tui_draw_waterfall(frame, area, node, m, pal, is_active); },
        RadialSpec => { tui_draw_radial_spec(frame, area, node, m, pal, is_active); },
        OctaveBlocks => { tui_draw_octave_blocks(frame, area, node, m, pal, is_active); },
        Oscilloscope => { tui_draw_oscilloscope(frame, area, node, m, pal, is_active); },
        RollingWave => { tui_draw_rolling_wave(frame, area, node, m, pal, is_active); },
        Goniometer => { tui_draw_goniometer(frame, area, node, m, pal, is_active); },
        PhaseRadar => { tui_draw_phase_radar(frame, area, node, m, pal, is_active); },
        MetersTile => { tui_draw_meters_tile(frame, area, m, pal, is_active); },
        AnalogVu => { tui_draw_analog_vu_tile(frame, area, m, is_active); },
        LoudnessHist => { tui_draw_loudness_hist(frame, area, m, pal, is_active); },
        ReactiveArt => { tui_draw_reactive_art(frame, area, node, m, pal, is_active); },
        TapeDeck => { tui_draw_tape_deck(frame, area, m, false, is_active, pal); },
        WasmPlugin => { tui_draw_wasm_plugin(frame, area, node, m, pal, pane_idx, is_active); },
        MilkDropSlot => { milk_render_slot(frame, area, node, m, pal, pane_idx, is_active); },
    }
}

fn tui_vis_rail_active(m: const TuiModel&) -> bool {
    return m.vis_layout.show_meter_rail && (m.last_area_w == 0 || m.last_area_w >= 90);
}

fn tui_vis_widget_cyclable(m: const TuiModel&, w: VisWidgetKind) -> bool {
    return match w {
        TapeDeck => false,
        MetersTile => !tui_vis_rail_active(m),
        WasmPlugin => g_wasm_reg.count > 0,
        MilkDropSlot => g_milk_reg.count > 0,
        _ => true,
    };
}

fn tui_vis_picker_collect_widgets(rail_active: bool, out_slots: i64[>..]&) {
    out_slots.clear();
    let w_cnt = clamp(g_wasm_reg.count, 0, VIS_PLUGIN_MAX_FILES);
    let m_cnt = clamp(g_milk_reg.count, 0, MILK_MAX_PRESETS);
    for wi in VIS_WIDGET_COUNT {
        let w = vis_widget_from_i64(wi);
        if w == VisWidgetKind.TapeDeck { continue; }
        if w == VisWidgetKind.MetersTile && rail_active { continue; }
        if w == VisWidgetKind.WasmPlugin && w_cnt > 0 { continue; }
        if w == VisWidgetKind.MilkDropSlot && m_cnt > 0 { continue; }
        out_slots.push(wi);
    }
    for i in w_cnt { out_slots.push(VIS_WIDGET_COUNT + i); }
    for i in m_cnt { out_slots.push(VIS_WIDGET_COUNT + w_cnt + i); }
}

fn tui_vis_picker_count_for(m: const TuiModel&, tab: u8) -> i64 {
    tui_theme_ensure_init();
    if tab == 1 { return VIS_PRESET_COUNT; }
    if tab == 2 { return clamp(g_theme_reg.count, 1, TUI_THEME_CAP); }
    var slots: i64[>..] = [];
    tui_vis_picker_collect_widgets(tui_vis_rail_active(m), slots);
    return slots.len;
}

fn tui_vis_picker_count(tab: u8) -> i64 {
    tui_theme_ensure_init();
    if tab == 1 { return VIS_PRESET_COUNT; }
    if tab == 2 { return clamp(g_theme_reg.count, 1, TUI_THEME_CAP); }
    var slots: i64[>..] = [];
    tui_vis_picker_collect_widgets(true, slots);
    return slots.len;
}

// Draws the centered 3-tab Picker modal (`0=Widget`, `1=Layout`, `2=Theme`) opened by `w` or `T`.
fn tui_draw_vis_picker_modal(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    tui_theme_sync_ui(m);
    let want_w = min(area.width, 62);
    let want_h = min(area.height, 22);
    guard want_w >= 20 && want_h >= 6 else { return; }
    let modal = loon::Rect {
        area.x + max(0, (area.width - want_w) / 2),
        area.y + max(0, (area.height - want_h) / 2),
        want_w,
        want_h,
    };
    m.vis_picker_rect = modal;
    loon::fill(frame, modal, tui_surface_style());
    let box = loon::panel(frame, modal, " Visualizer & Theme Picker (Esc Close) ", tui_cream_style());
    guard box.width >= 16 && box.height >= 4 else { return; }

    let tabs_labels: const u8[:][3] = ["Widget", "Layout", "Theme"];
    let tab_sel = clamp(m.vis_picker_tab as i64, 0, 2);
    loon::tabs(frame, loon::Rect { box.x, box.y, box.width, 1 }, tabs_labels[..], tab_sel, loon::Tabs {
        style:     g_ui_styles.surface_dim,
        highlight: loon::StylePatch { fg: loon::ColorChange.Set { g_ui_styles.highlight_fg }, bg: loon::ColorChange.Set { g_ui_styles.surface.bg }, bold: loon::Toggle.On, .. },
        divider:   " │ ",
        ..
    });

    var slots: i64[>..] = [];
    if m.vis_picker_tab == 0 {
        tui_vis_picker_collect_widgets(tui_vis_rail_active(m), slots);
    }
    let total = if m.vis_picker_tab == 0 { slots.len } else { tui_vis_picker_count_for(m, m.vis_picker_tab) };
    let sel = clamp(m.vis_picker_sel, 0, max(0, total - 1));
    let has_foot = box.height >= 5;
    let list_h: i64 = max(1, box.height - (if has_foot { 2 } else { 1 }));
    let offset = clamp(sel - list_h / 2, 0, max(0, total - list_h));
    let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
    let cur_node = m.vis_layout.nodes[al];

    let w_cnt = clamp(g_wasm_reg.count, 0, VIS_PLUGIN_MAX_FILES);
    for r in min(list_h, total - offset) {
        let idx = offset + r;
        let raw = if m.vis_picker_tab == 0 { slots[idx] } else { idx };
        let is_cur = if m.vis_picker_tab == 0 {
            if raw < VIS_WIDGET_COUNT {
                raw == vis_widget_to_i64(cur_node.widget)
            } else if raw < VIS_WIDGET_COUNT + w_cnt {
                cur_node.widget == VisWidgetKind.WasmPlugin && (raw - VIS_WIDGET_COUNT) == cur_node.plugin_idx
            } else {
                cur_node.widget == VisWidgetKind.MilkDropSlot && (raw - VIS_WIDGET_COUNT - w_cnt) == cur_node.milk_idx
            }
        } else if m.vis_picker_tab == 1 {
            idx == vis_preset_to_i64(m.vis_layout.preset)
        } else {
            idx == m.active_theme
        };
        let is_ovr = (m.vis_picker_tab == 2) && (idx == cur_node.palette_ovr);
        var nm: u8[>..] = [];
        var is_empty_hint = false;
        if m.vis_picker_tab == 0 {
            if raw < VIS_WIDGET_COUNT {
                let w = vis_widget_from_i64(raw);
                nm.append(vis_widget_title(w));
                if w == VisWidgetKind.WasmPlugin {
                    nm.append(" [empty: plugins/]");
                    is_empty_hint = true;
                } else if w == VisWidgetKind.MilkDropSlot {
                    nm.append(" [empty: milk/]");
                    is_empty_hint = true;
                }
            } else if raw < VIS_WIDGET_COUNT + w_cnt {
                nm.append("WASM: ");
                nm.append(vis_plugin_entry_name(g_wasm_reg.entries[raw - VIS_WIDGET_COUNT]));
            } else {
                let me .= g_milk_reg.entries[raw - VIS_WIDGET_COUNT - w_cnt];
                nm.append(if me.has_hlsl { "Milk [1.x]: " } else { "Milk: " });
                nm.append(milk_preset_entry_name(me));
            }
        } else if m.vis_picker_tab == 1 {
            nm.append(vis_preset_name(vis_preset_from_i64(idx)));
        } else {
            nm.append(tui_theme_get_name(idx));
        }
        let mark = if idx == sel { "> " } else { "  " };
        let tag = if is_cur && is_ovr { " [Active+Pane]" } else if is_cur { " [Active]" } else if is_ovr { " [Pane Ovr]" } else { "" };
        let line = str(mark, nm[..], tag);
        let st = if idx == sel {
            g_ui_styles.sel_row
        } else if is_cur || is_ovr {
            g_ui_styles.surface_warn
        } else if is_empty_hint {
            g_ui_styles.surface_dim
        } else {
            tui_surface_style()
        };
        let row_r = loon::Rect { box.x, box.y + 1 + (r as i32), box.width, 1 };
        loon::fill(frame, row_r, st);
        loon::text(frame, row_r, box.x, row_r.y, line[..], st);
    }

    if has_foot {
        let fhint = if m.vis_picker_tab == 2 {
            "Enter: Global | a: Pane Override | r: Reset Pane | Tab: Switch"
        } else {
            "Enter: Apply | Up/Down: Move | Tab: Switch Tab | Esc: Close"
        };
        loon::text(frame, box, box.x, box.y + box.height - 1, fhint, g_ui_styles.surface_dim);
    }
}
