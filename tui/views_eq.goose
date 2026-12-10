// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// View 1 (`Equalizer APO + Analysis`): Braille magnitude/phase + FFT underlay,
// parametric band table, graphic 10/15/31 fader bank, and preset/APO overlay.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa from "..";
import kometa_ipc from "../ipc";

fn tui_eq_mode_label(mode: u8) -> const u8[:] {
    if mode == 1 { return "Graphic-10"; }
    if mode == 2 { return "Graphic-15"; }
    if mode == 3 { return "Graphic-31"; }
    return "Parametric";
}

fn tui_biquad_short(k: u8) -> const u8[:] {
    if k == 0 { return "LP"; }
    if k == 1 { return "HP"; }
    if k == 2 { return "BP"; }
    if k == 3 { return "LS"; }
    if k == 4 { return "HS"; }
    if k == 6 { return "NO"; }
    if k == 7 { return "AP"; }
    return "PK";
}

fn tui_ch_short(ch: u8) -> const u8[:] {
    if ch == 1 { return "L"; }
    if ch == 2 { return "R"; }
    return "All";
}

fn tui_draw_eq_curve(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let s .= m.snap;
    var pre_s: u8[>..] = [];
    var pk_s:  u8[>..] = [];
    tui_fmt_fixed1(s.eq_preamp_db, pre_s);
    tui_fmt_fixed1(m.peak_gain_db, pk_s);
    let mode_lbl = tui_eq_mode_label(s.eq_mode);
    let pres = if s.eq_preset_len > 0 { kometa_ipc::ipc_text(s.eq_preset, s.eq_preset_len) } else { "Custom" };
    let title = str(
        " EQ [", mode_lbl,
        "] Pre:", pre_s[..], "dB",
        if s.eq_auto_preamp { "(Auto)" } else { "" },
        " Peak:", pk_s[..], "dB  Preset:", pres,
        if s.eq_bypass { " BYPASSED " } else { " " },
    );
    let box = loon::panel(frame, area, title[..], if s.eq_bypass { tui_dim_style() } else { tui_cream_style() });
    m.eq_mode_rect = loon::Rect { area.x + 1, area.y, min(area.width, 6 + (mode_lbl.len as i32)), 1 };
    let pre_x0 = area.x + 8 + (mode_lbl.len as i32);
    let pre_lbl_w = 6 + (pre_s.len as i32) + (if s.eq_auto_preamp { 6 } else { 0 });
    if pre_x0 < area.x + area.width - 2 {
        m.eq_preamp_rect = loon::Rect { pre_x0, area.y, min(area.x + area.width - 1 - pre_x0, pre_lbl_w), 1 };
    }
    if m.num_edit == NumEditTarget.EqPreamp && pre_x0 + 4 < area.x + area.width - 2 {
        let ed_w = min(7, area.x + area.width - 1 - (pre_x0 + 4));
        if ed_w >= 4 {
            m.num_rect = loon::Rect { pre_x0 + 4, area.y, ed_w, 1 };
            tui_draw_num_editor(frame, m.num_rect, m);
        }
    }
    guard box.width >= 10 && box.height >= 4 else { return; }

    let plot_h = box.height - 1;
    let plot_area = loon::Rect { box.x, box.y, box.width, plot_h };
    var max_abs: f64 = 0.0;
    for i in TUI_EQ_CURVE_POINTS {
        let a = abs(m.mag_db[i] as f64);
        if a > max_abs { max_abs = a; }
    }
    let y_span: f64 = if max_abs > 11.5 { 24.0 } else { 12.0 };
    m.eq_plot_rect = plot_area;
    m.eq_y_span = y_span;

    let bounds = loon::PlotBounds { x_min: 0.0, x_max: 127.0, y_min: -y_span, y_max: y_span };
    guard loon::canvas_begin(g_eq_canvas, plot_area.width, plot_area.height, bounds, loon::Marker.Braille) else { return; }

    // Pass 1: Subtle log-frequency vertical grid (100Hz / 1kHz / 10kHz), ±dB lines, 0 dB line, & FFT underlay.
    // Rendered separately so grid/FFT dots never merge into EQ curve Braille cells (`mask |= bit`).
    let grid_st = loon::Style { fg: g_ui_styles.border_idle.fg, bg: g_ui_styles.deck.bg, dim: true, .. };
    let v_lines: f64[3] = [29.6, 71.9, 114.2];
    for vx in v_lines {
        loon::canvas_line(g_eq_canvas, loon::PlotPoint { vx, -y_span }, loon::PlotPoint { vx, y_span }, grid_st);
    }
    let h_step = y_span * 0.5;
    loon::canvas_line(g_eq_canvas, loon::PlotPoint { 0.0, h_step }, loon::PlotPoint { 127.0, h_step }, grid_st);
    loon::canvas_line(g_eq_canvas, loon::PlotPoint { 0.0, -h_step }, loon::PlotPoint { 127.0, -h_step }, grid_st);

    let vis_n = clamp(m.vis.band_count as i64, 0, 64);
    let fft_st = g_ui_styles.border_idle;
    for bi in vis_n {
        let lvl_db = ((m.vis.levels_q[bi] as f64) / 255.0) * 60.0 - 60.0;
        let y_top = clamp(-y_span + ((lvl_db + 60.0) / 60.0) * (y_span * 1.15), -y_span, y_span * 0.15);
        let x_pos = (bi * 127.0) / max(1, vis_n - 1);
        loon::canvas_line(g_eq_canvas, loon::PlotPoint { x_pos, -y_span }, loon::PlotPoint { x_pos, y_top }, fft_st);
    }
    loon::canvas_line(g_eq_canvas, loon::PlotPoint { 0.0, 0.0 }, loon::PlotPoint { 127.0, 0.0 }, tui_dim_style());
    if m.show_phase {
        let ph_st = tui_dim_style();
        for i in TUI_EQ_CURVE_POINTS {
            let ph_y = clamp((m.phase_rad[i] / 3.14159265) * (y_span * 0.72), -y_span + 0.3, y_span - 0.3);
            loon::canvas_point(g_eq_canvas, loon::PlotPoint { i, ph_y }, ph_st);
        }
    }
    loon::render_canvas(frame, plot_area, g_eq_canvas);

    // Pass 2: Sample EQ curve smoothly at every exact Braille subpixel column (`pw = width * 2`)
    // so horizontal regions stay a crisp single dot row and slopes avoid irregular X-stretching.
    let pw = max(2, plot_area.width * 2);
    let px_bounds = loon::PlotBounds { x_min: 0.0, x_max: pw - 1, y_min: -y_span, y_max: y_span };
    guard loon::canvas_begin(g_eq_canvas, plot_area.width, plot_area.height, px_bounds, loon::Marker.Braille) else { return; }
    let line_style = if s.eq_bypass { tui_dim_style() } else { tui_accent_style() };
    var prev_y: f64 = 0.0;
    for px in pw {
        let t = (px * (TUI_EQ_CURVE_POINTS - 1) * 1.0) / ((pw - 1) * 1.0);
        let i0 = clamp(t as! i64, 0, TUI_EQ_CURVE_POINTS - 1);
        let i1 = min(TUI_EQ_CURVE_POINTS - 1, i0 + 1);
        let f = clamp(t - (i0 * 1.0), 0.0, 1.0);
        let y_raw = m.mag_db[i0] * (1.0 - f) + m.mag_db[i1] * f;
        let y_cur = clamp(y_raw, -y_span + 0.2, y_span - 0.2);
        let seg_st = if !s.eq_bypass && y_cur > 0.5 { tui_cream_style() } else { line_style };
        if px == 0 {
            loon::canvas_point(g_eq_canvas, loon::PlotPoint { 0.0, y_cur }, seg_st);
        } else {
            loon::canvas_line(g_eq_canvas, loon::PlotPoint { px - 1, prev_y }, loon::PlotPoint { px, y_cur }, seg_st);
        }
        prev_y = y_cur;
    }

    // Pass 2b: Parametric & active graphic band handles (draw flat 0dB graphic bands only when selected)
    let bc = clamp(s.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    for bi in bc {
        let b = s.eq_bands[bi];
        if !b.enabled { continue; }
        if s.eq_mode != 0 && bi != m.selected_band && abs(b.gain_db) <= 0.2 { continue; }
        let fx = clamp(kometa_dsp::dsp_log10(clamp(b.freq_hz, 20.0, 20000.0) / 20.0) / 3.0, 0.0, 1.0) * (pw - 1);
        let fy = clamp(b.gain_db + s.eq_preamp_db, -y_span + 0.4, y_span - 0.4);
        let nst = if bi == m.selected_band { tui_magenta_style() } else { tui_amber_style() };
        loon::canvas_point(g_eq_canvas, loon::PlotPoint { fx, fy }, nst);
        if bi == m.selected_band {
            loon::canvas_point(g_eq_canvas, loon::PlotPoint { clamp(fx - 1.0, 0.0, pw - 1), fy }, nst);
            loon::canvas_point(g_eq_canvas, loon::PlotPoint { clamp(fx + 1.0, 0.0, pw - 1), fy }, nst);
        }
    }

    loon::render_canvas(frame, plot_area, g_eq_canvas);
    let y_lbl_top = if y_span > 15.0 { "+24dB" } else { "+12dB" };
    let y_lbl_bot = if y_span > 15.0 { "-24dB" } else { "-12dB" };
    loon::text(frame, plot_area, plot_area.x, plot_area.y, y_lbl_top, tui_dim_style());
    if plot_area.height >= 5 {
        loon::text(frame, plot_area, plot_area.x, plot_area.y + plot_area.height / 2, "0dB", tui_dim_style());
        loon::text(frame, plot_area, plot_area.x, plot_area.y + plot_area.height - 1, y_lbl_bot, tui_dim_style());
    }
    if s.eq_band_count > 0 && m.selected_band >= 0 && m.selected_band < s.eq_band_count && plot_area.width >= 34 {
        let sb = s.eq_bands[m.selected_band];
        var f_s: u8[>..] = [];
        var g_s: u8[>..] = [];
        tui_fmt_fixed1(sb.freq_hz, f_s);
        tui_fmt_fixed1(sb.gain_db, g_s);
        let tag = str("#", m.selected_band + 1, " ", f_s[..], "Hz ", g_s[..], "dB");
        let tx = max(plot_area.x, plot_area.x + plot_area.width - (tag.len as i32) - 1);
        loon::text(frame, plot_area, tx, plot_area.y, tag[..], tui_magenta_style());
    }
    let label_y = box.y + plot_h;
    tui_vis_freq_axis(frame, box, label_y);
}

fn tui_draw_eq_presets(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let lay = ui_window(frame, area, UiWindowOptions {
        title:      " EQ Presets (Enter Load | s Save Custom | x Delete | Esc Close) ",
        focused:    true,
        closable:   true,
        close_id:   "eq_pres_close",
        surface_bg: true,
        ..
    }, g_ui_hits);
    let box = lay.inner;
    guard box.height >= 2 && box.width >= 10 else { return; }
    m.eq_body_rect = box;
    var labels: (const u8[:])[..72] = [];
    let builtins: const u8[:][5] = ["Flat", "Warm", "Vocal", "BassBoost", "Radio"];
    for b in builtins { let _ = labels.try_push(b); }
    for i in m.presets.count {
        let nm = kometa_ipc::ipc_text(m.presets.names[i][..], m.presets.lens[i]);
        if nm.len > 0 { let _ = labels.try_push(nm); }
    }
    g_eq_preset_menu.list.selected = clamp(m.preset_list.selected, 0, max(0, labels.len - 1));
    ui_menu(frame, box, labels[..], g_eq_preset_menu, g_ui_hits, UiMenuOptions {
        focused:    true,
        id_prefix:  "eq_pres",
        surface_bg: true,
        ..
    });
    m.preset_list.selected = g_eq_preset_menu.list.selected;
    m.preset_list.offset = g_eq_preset_menu.list.offset;
}

fn tui_draw_eq_apo_drawer(frame: loon::Frame&, area: loon::Rect) {
    let lay = ui_window(frame, area, UiWindowOptions {
        title:      " Equalizer APO Rules (Ctrl+S Apply | Esc Cancel) ",
        focused:    true,
        closable:   true,
        close_id:   "eq_apo_close",
        surface_bg: true,
        ..
    }, g_ui_hits);
    let box = lay.inner;
    guard box.height >= 1 && box.width >= 8 else { return; }
    let opts = loon::EditorOptions {
        multiline:   true,
        placeholder: "Preamp: -2.0 dB\nFilter: ON PK Fc 1000 Hz Gain 4.5 dB Q 1.41",
        focused:     true,
        style:       tui_surface_style(),
        ..
    };
    loon::editor_draw(frame, box, g_apo_editor, opts);
}

fn tui_append_pad_left(out: u8[>..]&, s: const u8[:], width: i64) {
    let n_pad = max(0, width - s.len);
    for _ in n_pad { out.push(' '); }
    out.append(s);
}

fn tui_draw_eq_table(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let box = loon::panel(frame, area, " Parametric Bands (f Type | C Ch | Press 'i'/'+' Add | x Del | e On | Enter/DblClick Edit) ", tui_dim_style());
    guard box.height >= 2 && box.width >= 20 else { return; }
    m.eq_body_rect = loon::Rect { box.x, box.y + 1, box.width, max(0, box.height - 1) };
    let bc = clamp(m.snap.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    if bc == 0 {
        loon::text(frame, box, box.x, box.y, "No active bands. Press 'i'/'+' to add a Peaking band or 'p' for presets.", tui_dim_style());
        if box.height >= 3 {
            m.eq_add_btn_rect = ui_draw_interactive_chip(
                frame, loon::Rect { box.x, box.y + 1, min(box.width, 9), 1 }, "eq_add", "[+ Add]",
                UiHitRole.Pill, g_ui_hits, false, false, false, "accent", 0, 0,
            );
        }
        return;
    }

    let rows_vis = max(1, box.height - 1);
    let offset = clamp(m.selected_band - rows_vis / 2, 0, max(0, bc - rows_vis));
    loon::text(frame, box, box.x, box.y, "  #  En  Ch   Type    Freq Hz      Q     Gain dB", tui_cream_style());

    for r in min(rows_vis as i64, bc - offset) {
        let idx = offset + r;
        let b = m.snap.eq_bands[idx];
        var f_s:  u8[>..] = [];
        var q_s:  u8[>..] = [];
        var g_s:  u8[>..] = [];
        var line: u8[>..] = [];
        tui_fmt_fixed1(b.freq_hz, f_s);
        tui_fmt_fixed2(b.q, q_s);
        tui_fmt_fixed1(b.gain_db, g_s);
        line.append(if idx == m.selected_band { ">" } else { " " });
        line.append(if idx < 9 { " " } else { "" });
        line.append(str(idx + 1, "  ", if b.enabled { "ON " } else { "off" }, " ", tui_ch_short(b.channel), if b.channel == 0 { "  " } else { "    " }, tui_biquad_short(b.kind), " "));
        tui_append_pad_left(line, f_s[..], 8);
        line.append(" Hz  Q=");
        tui_append_pad_left(line, q_s[..], 5);
        line.append("  ");
        tui_append_pad_left(line, g_s[..], 6);
        line.append("dB");
        let st = if idx == m.selected_band {
            g_ui_styles.sel_row
        } else if !b.enabled {
            tui_dim_style()
        } else {
            tui_deck_style()
        };
        let row_rect = loon::Rect { box.x, box.y + 1 + (r as i32), box.width, 1 };
        loon::fill(frame, row_rect, st);
        loon::text(frame, row_rect, box.x, row_rect.y, line[..], st);
        if idx == m.num_band && m.num_edit != NumEditTarget.None {
            let er = match m.num_edit {
                ParamFreq => loon::Rect { box.x + 17, row_rect.y, min(8, max(0, box.width - 17)), 1 },
                ParamQ => loon::Rect { box.x + 32, row_rect.y, min(5, max(0, box.width - 32)), 1 },
                ParamGain => loon::Rect { box.x + 39, row_rect.y, min(6, max(0, box.width - 39)), 1 },
                _ => loon::Rect { .. },
            };
            if er.width >= 3 {
                m.num_rect = er;
                tui_draw_num_editor(frame, er, m);
            }
        }
    }
}

fn tui_draw_eq_faders(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let box = loon::panel(frame, area, str(" ", tui_eq_mode_label(m.snap.eq_mode), " Faders (Drag/Wheel dB | DblClick Edit) "), tui_dim_style());
    guard box.height >= 4 && box.width >= 10 else { return; }
    m.eq_body_rect = box;
    let bc = clamp(m.snap.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    guard bc > 0 else { return; }

    var max_band_abs: f64 = 0.0;
    for i in bc {
        let a = abs(m.snap.eq_bands[i].gain_db);
        if a > max_band_abs { max_band_abs = a; }
    }
    let fader_span: f64 = if max_band_abs > 11.5 { 24.0 } else { 12.0 };
    let col_w:      i32 = if bc <= 16 { clamp(box.width / (bc as! i32), 6, 9) } else { 6 };
    let vis_cols = max(1, (box.width / col_w) as i64);
    let shown = min(vis_cols, bc);
    let x_pad = if bc <= 16 { max(0, (box.width - (shown as! i32) * col_w) / 2) } else { 0 };
    m.fader_scroll = clamp(m.selected_band - vis_cols / 2, 0, max(0, bc - vis_cols));
    let bar_h = max(1, box.height - 2);
    m.eq_fader_y0 = box.y + 1;
    m.eq_fader_h = bar_h;
    m.eq_fader_span = fader_span;
    let mid_row = bar_h / 2;
    let up_px_max = max(1, mid_row * 2 + 1);
    let dn_px_max = max(1, (bar_h - mid_row) * 2 - 1);

    for vi in min(vis_cols, bc - m.fader_scroll) {
        let idx = m.fader_scroll + vi;
        let b = m.snap.eq_bands[idx];
        let x0 = box.x + x_pad + (vi as i32) * col_w;
        let sel = (idx == m.selected_band);
        let st = if sel {
            tui_magenta_style()
        } else if b.gain_db > 4.0 {
            tui_amber_style()
        } else if b.gain_db > 0.2 {
            tui_cream_style()
        } else if b.gain_db < -0.2 {
            tui_accent_style()
        } else {
            tui_deck_style()
        };

        var g_s: u8[>..] = [];
        tui_fmt_fixed1(b.gain_db, g_s);
        loon::text(frame, loon::Rect { x0, box.y, col_w, 1 }, x0 + 1, box.y, g_s[..], if sel { tui_magenta_style() } else { tui_dim_style() });
        if m.num_edit == NumEditTarget.GraphicGain && idx == m.num_band {
            let er = loon::Rect { x0 + 1, box.y, max(5, col_w - 1), 1 };
            m.num_rect = er;
            tui_draw_num_editor(frame, er, m);
        }

        var lo_py: i32 = -1;
        var hi_py: i32 = -1;
        if b.gain_db >= 0.2 {
            let steps = clamp((clamp(b.gain_db / fader_span, 0.0, 1.0) * (up_px_max * 1.0) + 0.5) as! i32, 1, up_px_max);
            hi_py = mid_row * 2;
            lo_py = max(0, hi_py + 1 - steps);
        } else if b.gain_db <= -0.2 {
            let steps = clamp((clamp(-b.gain_db / fader_span, 0.0, 1.0) * (dn_px_max * 1.0) + 0.5) as! i32, 1, dn_px_max);
            lo_py = mid_row * 2 + 1;
            hi_py = min(bar_h * 2 - 1, lo_py - 1 + steps);
        }

        for r in bar_h {
            let y = box.y + 1 + r;
            if r == mid_row && lo_py < 0 {
                loon::text(frame, loon::Rect { x0 + 1, y, 3, 1 }, x0 + 1, y, if sel { "─◆─" } else { "─┼─" }, if sel { st } else { tui_dim_style() });
                continue;
            }
            let p_top = r * 2;
            let p_bot = p_top + 1;
            let top_on = lo_py >= 0 && p_top >= lo_py && p_top <= hi_py;
            let bot_on = lo_py >= 0 && p_bot >= lo_py && p_bot <= hi_py;
            let glyph = if top_on && bot_on {
                "█"
            } else if top_on {
                "▀"
            } else if bot_on {
                "▄"
            } else {
                "│"
            };
            let cst = if top_on || bot_on { st } else { tui_dim_style() };
            loon::text(frame, loon::Rect { x0 + 2, y, 2, 1 }, x0 + 2, y, glyph, cst);
        }

        let hz_lbl = if b.freq_hz >= 1000.0 {
            let tenths = ((b.freq_hz / 100.0 + 0.05) as! i64);
            let whole = tenths / 10;
            let rem = tenths % 10;
            if rem == 0 { str(whole, "k") } else { str(whole, ".", rem, "k") }
        } else {
            str((b.freq_hz + 0.5) as! i64)
        };
        loon::text(frame, loon::Rect { x0 + 1, box.y + 1 + bar_h, col_w - 1, 1 }, x0 + 1, box.y + 1 + bar_h, hz_lbl[..], if sel { tui_magenta_style() } else { tui_dim_style() });
    }
}

fn tui_eq_mode_pill_label(mode: u8, avail_w: i32) -> const u8[:] {
    if mode == 1 { return "[m:G-10]"; }
    if mode == 2 { return "[m:G-15]"; }
    if mode == 3 { return "[m:G-31]"; }
    return if avail_w >= 69 { "[m:Param]" } else { "[m:Mode]" };
}

fn tui_draw_eq_preset_bar(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_surface_style());
    m.eq_preset_bar_rect = area;
    let presets:     const u8[:][5] = ["[Flat]", "[Warm]", "[Vocal]", "[Bass]", "[Radio]"];
    let match_names: const u8[:][5] = ["Flat", "Warm", "Vocal", "BassBoost", "Radio"];
    let pres_ids:    const u8[:][5] = ["eq_pres:0", "eq_pres:1", "eq_pres:2", "eq_pres:3", "eq_pres:4"];
    let active_pres = if m.snap.eq_preset_len > 0 { kometa_ipc::ipc_text(m.snap.eq_preset, m.snap.eq_preset_len) } else { "" };
    for pi in 5 {
        let px = area.x + TUI_EQ_PILL_X0[pi];
        let pw = TUI_EQ_PILL_X1[pi] - TUI_EQ_PILL_X0[pi];
        let is_act = active_pres == match_names[pi];
        let _ = ui_draw_interactive_chip(
            frame, loon::Rect { px, area.y, pw, 1 }, pres_ids[pi], presets[pi],
            UiHitRole.Pill, g_ui_hits, is_act, false, false, "default", 0, pi as! i32,
        );
    }

    loon::text(frame, area, area.x + 37, area.y, "│", g_ui_styles.surface_dim);
    let byp_lbl = if m.snap.eq_bypass { "[Byp:ON]" } else { "[Byp:--]" };
    let byp_var = if m.snap.eq_bypass { "xfade" } else { "default" };
    let _ = ui_draw_interactive_chip(
        frame, loon::Rect { area.x + TUI_EQ_PILL_X0[5], area.y, 8, 1 }, "eq_bypass", byp_lbl,
        UiHitRole.Toggle, g_ui_hits, false, false, false, byp_var, 0, 0,
    );

    let auto_lbl = if m.snap.eq_auto_preamp { "[Auto:ON]" } else { "[Auto:--]" };
    let auto_var = if !m.snap.eq_auto_preamp && m.peak_gain_db > 0.5 && !m.snap.eq_bypass { "warn" } else { "default" };
    let _ = ui_draw_interactive_chip(
        frame, loon::Rect { area.x + TUI_EQ_PILL_X0[6], area.y, 9, 1 }, "eq_auto", auto_lbl,
        UiHitRole.Toggle, g_ui_hits, m.snap.eq_auto_preamp, false, false, auto_var, 0, 0,
    );

    if area.width >= 68 {
        loon::text(frame, area, area.x + 58, area.y, "│", g_ui_styles.surface_dim);
        let mode_lbl = tui_eq_mode_pill_label(m.snap.eq_mode, area.width);
        let mp_w = min((mode_lbl.len as i32), area.width - TUI_EQ_PILL_X0[7]);
        let _ = ui_draw_interactive_chip(
            frame, loon::Rect { area.x + TUI_EQ_PILL_X0[7], area.y, mp_w, 1 }, "eq_mode", mode_lbl,
            UiHitRole.Pill, g_ui_hits, false, false, false, "accent", 0, 0,
        );
    }
    if m.snap.eq_mode == 0 && area.width >= 78 && m.snap.eq_band_count < kometa_dsp::EQ_MAX_BANDS {
        let ax = area.x + 71;
        let aw = min(7, area.x + area.width - ax);
        if aw >= 7 {
            m.eq_add_btn_rect = ui_draw_interactive_chip(
                frame, loon::Rect { ax, area.y, aw, 1 }, "eq_add", "[+ Add]",
                UiHitRole.Pill, g_ui_hits, false, false, false, "ok", 0, 0,
            );
        }
    }
}

// Draws View 1 (`Equalizer APO + Analysis`).
fn tui_draw_eq_view(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    m.eq_view_rect = area;
    var rows: loon::Rect[>..] = [];
    let split_pct = clamp(m.eq_split_pct, 20, 75);
    let max_top = max(6, area.height - 6);
    let raw_top = if m.eq_top_rows > 0 { m.eq_top_rows } else { (area.height * split_pct) / 100 };
    let top_h = clamp(raw_top, 6, max_top);
    loon::split(area, loon::Axis.Vertical, [loon::fixed(top_h as! u16), loon::flex()], rows);
    tui_draw_eq_curve(frame, rows[0], m);
    if rows[0].height >= 3 {
        let div_y = rows[0].y + rows[0].height - 1;
        m.eq_div_rect = loon::Rect { area.x, div_y, area.width, 1 };
    }
    if m.show_presets {
        tui_draw_eq_presets(frame, rows[1], m);
    } else if m.show_apo_drawer {
        tui_draw_eq_apo_drawer(frame, rows[1]);
    } else {
        var body = rows[1];
        if body.height >= 7 && body.width >= 58 {
            var bsplit: loon::Rect[>..] = [];
            loon::split(body, loon::Axis.Vertical, [loon::fixed(1), loon::flex()], bsplit);
            tui_draw_eq_preset_bar(frame, bsplit[0], m);
            body = bsplit[1];
        }
        if m.snap.eq_mode == 0 {
            tui_draw_eq_table(frame, body, m);
        } else {
            tui_draw_eq_faders(frame, body, m);
        }
    }
}
