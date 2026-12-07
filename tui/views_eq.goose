// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// View 1 (`Equalizer APO + Analysis`): Braille magnitude/phase + FFT underlay,
// parametric band table, graphic 10/15/31 fader bank, and preset/APO overlay.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa_dsp from "..";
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

fn tui_draw_eq_curve(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    let s .= m.snap;
    var pre_s: u8[>..] = [];
    var pk_s:  u8[>..] = [];
    tui_fmt_fixed1(s.eq_preamp_db, pre_s);
    tui_fmt_fixed1(m.peak_gain_db, pk_s);
    let pres = if s.eq_preset_len > 0 { kometa_ipc::ipc_text(s.eq_preset, s.eq_preset_len) } else { "Custom" };
    let title = str(
        " EQ [", tui_eq_mode_label(s.eq_mode),
        "] Pre:", pre_s[..], "dB",
        if s.eq_auto_preamp { "(Auto)" } else { "" },
        " Peak:", pk_s[..], "dB  Preset:", pres,
        if s.eq_bypass { " [BYPASSED] " } else { " " },
    );
    let box = loon::panel(frame, area, title[..], if s.eq_bypass { tui_dim_style() } else { loon::Style { .. } });
    guard box.width >= 10 && box.height >= 4 else { return; }

    let plot_h = box.height - 1;
    let plot_area = loon::Rect { box.x, box.y, box.width, plot_h };
    var max_abs: f64 = 0.0;
    for i in TUI_EQ_CURVE_POINTS {
        let a = abs(m.mag_db[i] as f64);
        if a > max_abs { max_abs = a; }
    }
    let y_span: f64 = if max_abs > 11.5 { 24.0 } else { 12.0 };
    let bounds = loon::PlotBounds { x_min: 0.0, x_max: 127.0, y_min: -y_span, y_max: y_span };
    guard loon::canvas_begin(g_eq_canvas, plot_area.width, plot_area.height, bounds, loon::Marker.Braille) else { return; }

    // 1. Live FFT spectrum underlay mapped cleanly into plot bounds
    let vis_n = clamp(m.vis.band_count as i64, 0, 64);
    for bi in vis_n {
        let lvl_db = ((m.vis.levels_q[bi] as f64) / 255.0) * 60.0 - 60.0;
        let y_top = clamp(-y_span + ((lvl_db + 60.0) / 60.0) * (y_span * 1.25), -y_span, y_span * 0.25);
        let x_pos = (bi * 127.0) / max(1, vis_n - 1);
        loon::canvas_line(g_eq_canvas, loon::PlotPoint { x_pos, -y_span }, loon::PlotPoint { x_pos, y_top }, tui_dim_style());
    }

    // 2. 0 dB horizontal reference line
    loon::canvas_line(g_eq_canvas, loon::PlotPoint { 0.0, 0.0 }, loon::PlotPoint { 127.0, 0.0 }, tui_dim_style());

    // 3. Optional soft phase curve + bright composite magnitude curve
    let line_style = if s.eq_bypass { tui_dim_style() } else { tui_accent_style() };
    for i in TUI_EQ_CURVE_POINTS {
        if m.show_phase {
            let ph_y = clamp((m.phase_rad[i] / 3.14159265) * (y_span * 0.72), -y_span + 0.3, y_span - 0.3);
            loon::canvas_point(g_eq_canvas, loon::PlotPoint { i, ph_y }, loon::Style { fg: loon::rgb(0x475569), .. });
        }
        if i + 1 < TUI_EQ_CURVE_POINTS {
            let y0 = clamp(m.mag_db[i] as f64, -y_span + 0.2, y_span - 0.2);
            let y1 = clamp(m.mag_db[i + 1] as f64, -y_span + 0.2, y_span - 0.2);
            let seg_st = if !s.eq_bypass && (y0 > 0.5 || y1 > 0.5) { tui_warn_style() } else { line_style };
            loon::canvas_line(g_eq_canvas, loon::PlotPoint { i, y0 }, loon::PlotPoint { i + 1, y1 }, seg_st);
        }
    }

    loon::render_canvas(frame, plot_area, g_eq_canvas);
    let y_lbl_top = if y_span > 15.0 { "+24dB" } else { "+12dB" };
    loon::text(frame, plot_area, plot_area.x, plot_area.y, y_lbl_top, tui_dim_style());
    let label_y = box.y + plot_h;
    loon::text(frame, box, box.x, label_y, "20Hz", tui_dim_style());
    if box.width >= 36 {
        loon::text(frame, box, box.x + box.width / 3, label_y, "200Hz", tui_dim_style());
        loon::text(frame, box, box.x + (box.width * 2) / 3, label_y, "2kHz", tui_dim_style());
    }
    if box.width >= 16 {
        loon::text(frame, box, box.x + box.width - 5, label_y, "20kHz", tui_dim_style());
    }
}

fn tui_draw_eq_presets(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    let box = loon::panel(frame, area, " EQ Presets (Enter Load | s Save Custom | x Delete | Esc Close) ", tui_accent_style());
    guard box.height >= 2 && box.width >= 10 else { return; }
    var labels: (const u8[:])[..72] = [];
    let builtins: const u8[:][5] = ["Flat", "Warm", "Vocal", "BassBoost", "Radio"];
    for b in builtins { let _ = labels.try_push(b); }
    for i in m.presets.count {
        let nm = kometa_ipc::ipc_text(m.presets.names[i][..], m.presets.lens[i]);
        if nm.len > 0 { let _ = labels.try_push(nm); }
    }
    loon::list(frame, box, labels[..], m.preset_list, loon::Style { .. }, tui_accent_style());
}

fn tui_draw_eq_apo_drawer(frame: loon::Frame&, area: loon::Rect) {
    let box = loon::panel(frame, area, " Equalizer APO Rules (Ctrl+S Apply | Esc Cancel) ", tui_warn_style());
    guard box.height >= 1 && box.width >= 8 else { return; }
    let opts = loon::EditorOptions {
        multiline:   true,
        placeholder: "Preamp: -2.0 dB\nFilter: ON PK Fc 1000 Hz Gain 4.5 dB Q 1.41",
        focused:     true,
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
    let box = loon::panel(frame, area, " Parametric Bands (+/- Gain | ←/→ Freq | [/] Q | c Type | v Ch | e On/Off | n Add | x Del) ");
    guard box.height >= 2 && box.width >= 20 else { return; }
    let bc = clamp(m.snap.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    if bc == 0 {
        loon::text(frame, box, box.x, box.y, "No active bands. Press 'n' to add a Peaking band or 'p' for presets.", tui_dim_style());
        return;
    }

    let rows_vis = max(1, box.height - 1);
    let offset = clamp(m.selected_band - rows_vis / 2, 0, max(0, bc - rows_vis));
    loon::text(frame, box, box.x, box.y, "  #  En  Ch   Type    Freq Hz      Q     Gain dB", tui_dim_style());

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
            loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0x52D1DC), bold: true, .. }
        } else if !b.enabled {
            tui_dim_style()
        } else {
            loon::Style { .. }
        };
        let row_rect = loon::Rect { box.x, box.y + 1 + (r as i32), box.width, 1 };
        loon::fill(frame, row_rect, st);
        loon::text(frame, row_rect, box.x, row_rect.y, line[..], st);
    }
}

fn tui_draw_eq_faders(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    let box = loon::panel(frame, area, str(" ", tui_eq_mode_label(m.snap.eq_mode), " Faders (←/→ Select | +/- Gain | a AutoPreamp | P Preset) "));
    guard box.height >= 4 && box.width >= 10 else { return; }
    let bc = clamp(m.snap.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    guard bc > 0 else { return; }

    let col_w: i32 = if bc <= 16 { clamp(box.width / (bc as! i32), 6, 9) } else { 6 };
    let vis_cols = max(1, (box.width / col_w) as i64);
    let shown = min(vis_cols, bc);
    let x_pad = if bc <= 16 { max(0, (box.width - (shown as! i32) * col_w) / 2) } else { 0 };
    m.fader_scroll = clamp(m.selected_band - vis_cols / 2, 0, max(0, bc - vis_cols));
    let bar_h = max(1, box.height - 2);
    let mid_row = bar_h / 2;

    for vi in min(vis_cols, bc - m.fader_scroll) {
        let idx = m.fader_scroll + vi;
        let b = m.snap.eq_bands[idx];
        let x0 = box.x + x_pad + (vi as i32) * col_w;
        let sel = (idx == m.selected_band);
        let st = if sel { tui_accent_style() } else if b.gain_db > 0.2 { tui_ok_style() } else { loon::Style { .. } };

        var g_s: u8[>..] = [];
        tui_fmt_fixed1(b.gain_db, g_s);
        loon::text(frame, loon::Rect { x0, box.y, col_w, 1 }, x0 + 1, box.y, g_s[..], if sel { tui_accent_style() } else { tui_dim_style() });

        let fill_row = if b.gain_db >= 0.0 {
            mid_row - ((clamp(b.gain_db / 24.0, 0.0, 1.0) * mid_row + 0.5) as! i32)
        } else {
            mid_row + ((clamp(-b.gain_db / 24.0, 0.0, 1.0) * max(1, bar_h - 1 - mid_row) + 0.5) as! i32)
        };
        for r in bar_h {
            let y = box.y + 1 + r;
            let glyph = if r == fill_row {
                if sel { "◆" } else { "━" }
            } else if r == mid_row {
                "┼"
            } else if (r >= fill_row && r <= mid_row) || (r <= fill_row && r >= mid_row) {
                "┃"
            } else {
                "│"
            };
            loon::text(frame, loon::Rect { x0 + 2, y, 2, 1 }, x0 + 2, y, glyph, if r == fill_row || (r >= min(fill_row, mid_row) && r <= max(fill_row, mid_row)) { st } else { tui_dim_style() });
        }

        let hz_lbl = if b.freq_hz >= 1000.0 {
            let tenths = ((b.freq_hz / 100.0 + 0.05) as! i64);
            let whole = tenths / 10;
            let rem = tenths % 10;
            if rem == 0 { str(whole, "k") } else { str(whole, ".", rem, "k") }
        } else {
            str((b.freq_hz + 0.5) as! i64)
        };
        loon::text(frame, loon::Rect { x0 + 1, box.y + 1 + bar_h, col_w - 1, 1 }, x0 + 1, box.y + 1 + bar_h, hz_lbl[..], if sel { tui_accent_style() } else { tui_dim_style() });
    }
}

// Draws View 1 (`Equalizer APO + Analysis`).
fn tui_draw_eq_view(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    var rows: loon::Rect[>..] = [];
    let top_h = clamp((area.height * 48) / 100, 6, 18);
    loon::split(area, loon::Axis.Vertical, [loon::fixed(top_h as! u16), loon::flex()], rows);
    tui_draw_eq_curve(frame, rows[0], m);
    if m.show_presets {
        tui_draw_eq_presets(frame, rows[1], m);
    } else if m.show_apo_drawer {
        tui_draw_eq_apo_drawer(frame, rows[1]);
    } else if m.snap.eq_mode == 0 {
        tui_draw_eq_table(frame, rows[1], m);
    } else {
        tui_draw_eq_faders(frame, rows[1], m);
    }
}
