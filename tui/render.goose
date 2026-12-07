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
var g_scope_canvas: loon::Canvas     = loon::Canvas { .. };
var g_gonio_canvas: loon::Canvas     = loon::Canvas { .. };
var g_picker:       loon::FilePicker = loon::FilePicker { .. };
var g_url_editor:   loon::Editor     = loon::Editor { .. };
var g_apo_editor:   loon::Editor     = loon::Editor { .. };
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
    g_picker_ready = tui_open_cwd_picker();
}

fn tui_accent_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0x52D1DC), bold: true, .. };
}

fn tui_ok_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0x4ADE80), bold: true, .. };
}

fn tui_warn_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xFACC15), bold: true, .. };
}

fn tui_clip_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0xFFFFFF), bg: loon::rgb(0xDC2626), bold: true, .. };
}

fn tui_dim_style() -> loon::Style {
    return loon::Style { fg: loon::rgb(0x7C8798), dim: true, .. };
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
    let neg = v < 0.0;
    let mag = if neg { -v } else { v };
    let tenths = (mag * 10.0 + 0.5) as! i64;
    let w = tenths / 10;
    let f = tenths % 10;
    if neg && tenths > 0 { out.push('-'); }
    out.append(str(w, ".", f));
}

fn tui_fmt_fixed2(v: f64, out: u8[>..]&) {
    out.clear();
    let neg = v < 0.0;
    let mag = if neg { -v } else { v };
    let cents = (mag * 100.0 + 0.5) as! i64;
    let w = cents / 100;
    let f = cents % 100;
    if neg && cents > 0 { out.push('-'); }
    out.append(str(w, "."));
    if f < 10 { out.push('0'); }
    out.append(str(f));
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
    tui_fmt_mmss(pos_ms, pos_s);
    tui_fmt_mmss(s.duration_ms, dur_s);
    tui_fmt_fixed2(s.playback_rate, rate_s);
    let vol_pct = (s.volume * 100.0 + 0.5) as! i64;
    out.append(str(" ", pos_s[..], "/", dur_s[..], "  Vol:", vol_pct, "%  ", rate_s[..], "x",
        if s.pitch_preserve { "[WSOLA]" } else { "[VAR]" },
        if s.eq_bypass { " [EQ:BYP]" } else { " [EQ:ON]" }));
}

fn tui_header_gauge_width(m: const TuiModel&, area_w: i32, out_ctl: u8[>..]&) -> i32, i32 {
    tui_header_right_ctl(m, out_ctl);
    let rc_w = min(area_w, out_ctl.len as i32);
    let g_w = max(0, area_w - rc_w - 1);
    return g_w, rc_w;
}

fn tui_draw_header(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    guard area.height >= 2 && area.width >= 20 else { return; }
    let s .= m.snap;
    let badge = if !s.playing { "STOP" } else if s.paused { "PAUSE" } else if s.crossfading { "XFADE" } else { "PLAY" };
    let badge_style = if !s.playing || s.paused { tui_warn_style() } else { tui_ok_style() };

    let title = if s.icy_title_len > 0 {
        kometa_ipc::ipc_text(s.icy_title, s.icy_title_len)
    } else if s.title_len > 0 {
        kometa_ipc::ipc_text(s.title, s.title_len)
    } else if s.uri_len > 0 {
        kometa_ipc::ipc_text(s.uri, s.uri_len)
    } else if s.gen_active {
        "Signal Generator"
    } else {
        "(idle - open track/URL in Tab 3)"
    };
    let fmt = if s.format_len > 0 { kometa_ipc::ipc_text(s.format_name, s.format_len) } else { "PCM" };
    let ws_tag = if m.offline_mode { "OFFLINE" } else if m.connected { "WS:ON" } else { "WS:DISC" };

    loon::text(frame, area, area.x, area.y, str("[", badge, "] "), badge_style);
    let title_x = area.x + (badge.len as i32) + 3;
    let info_right = str(" ", s.sample_rate / 1000, "kHz ", fmt, if s.is_live { " LIVE " } else { " " }, "[", ws_tag, "]");
    let info_w = min(area.width, info_right.len as i32);
    let show_info = area.width > info_w + 10;
    if show_info {
        loon::text(frame, area, area.x + area.width - info_w, area.y, info_right[..], tui_dim_style());
    }
    let right_pad = if show_info { info_w + 1 } else { 0 };
    let avail_t = max(4, area.width - (title_x - area.x) - right_pad);
    let t_clip = loon::Rect { title_x, area.y, avail_t, 1 };
    loon::text(frame, t_clip, title_x, area.y, title, loon::Style { bold: true, .. });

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
        loon::line_gauge(frame, loon::Rect { area.x, area.y + 1, g_w, 1 }, frac, loon::LineGauge {
            filled: tui_accent_style(),
            label:  if s.is_live { "LIVE" } else { "" },
            ..
        });
    }
    loon::text(frame, area, area.x + area.width - rc_w, area.y + 1, right_ctl[..]);
}

fn tui_draw_tabs(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    let labels: const u8[:][3] = ["1 EQ APO", "2 Visualizer", "3 Queue & Sources"];
    let sel: i64 = match m.screen {
        EqAnalysis => 0,
        Visualizer => 1,
        QueueSources => 2,
    };
    loon::tabs(frame, area, labels[..], sel, loon::Tabs {
        highlight: loon::StylePatch { fg: loon::ColorChange.Set { loon::rgb(0x52D1DC) }, bold: loon::Toggle.On, .. },
        ..
    });
}

fn tui_draw_meter_rail(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    let box = loon::panel(frame, area, " Meters ", tui_dim_style());
    guard box.height >= 6 && box.width >= 10 else { return; }
    let v .= m.vis;
    var l_s:  u8[>..] = [];
    var r_s:  u8[>..] = [];
    var lu_s: u8[>..] = [];
    var cr_s: u8[>..] = [];
    tui_fmt_fixed1(v.l_peak_db, l_s);
    tui_fmt_fixed1(v.r_peak_db, r_s);
    tui_fmt_fixed1(v.lufs_s_db, lu_s);
    tui_fmt_fixed2(v.correlation, cr_s);

    var y = box.y;
    let cl = v.clip_l || m.clip_hold_l > 0;
    let cr = v.clip_r || m.clip_hold_r > 0;
    loon::text(frame, box, box.x, y, str("L ", l_s[..], "dB", if cl { " CLIP" } else { "" }), if cl { tui_clip_style() } else { loon::Style { .. } });
    y += 1;
    loon::line_gauge(frame, loon::Rect { box.x, y, box.width, 1 }, tui_db_norm(v.l_rms_db), loon::LineGauge {
        filled: tui_ok_style(), label: "Lrms", ..
    });
    y += 1;
    loon::text(frame, box, box.x, y, str("R ", r_s[..], "dB", if cr { " CLIP" } else { "" }), if cr { tui_clip_style() } else { loon::Style { .. } });
    y += 1;
    loon::line_gauge(frame, loon::Rect { box.x, y, box.width, 1 }, tui_db_norm(v.r_rms_db), loon::LineGauge {
        filled: tui_ok_style(), label: "Rrms", ..
    });
    y += 1;
    if y < box.y + box.height {
        var hl_s: u8[>..] = [];
        var hr_s: u8[>..] = [];
        tui_fmt_fixed1(v.l_hold_db, hl_s);
        tui_fmt_fixed1(v.r_hold_db, hr_s);
        loon::text(frame, box, box.x, y, str("Hold ", hl_s[..], "/", hr_s[..]), tui_dim_style());
        y += 1;
    }
    if y < box.y + box.height {
        loon::text(frame, box, box.x, y, str("LUFS-S ", lu_s[..]));
        y += 1;
    }
    if y < box.y + box.height {
        loon::text(frame, box, box.x, y, str("Corr   ", cr_s[..]), tui_accent_style());
        y += 1;
    }
    if y < box.y + box.height {
        let corr_f = clamp((v.correlation + 1.0) * 0.5, 0.0, 1.0);
        loon::line_gauge(frame, loon::Rect { box.x, y, box.width, 1 }, corr_f, loon::LineGauge {
            filled: tui_accent_style(), label: "-", ..
        });
        y += 1;
    }
    if y < box.y + box.height {
        let tap = if m.snap.vis_tap_pre_eq { "Pre-EQ" } else { "Post-EQ" };
        loon::text(frame, box, box.x, y, str("Tap:", tap), tui_dim_style());
        y += 1;
    }
    if y < box.y + box.height {
        loon::text(frame, box, box.x, y, str(
            if m.snap.lufs_norm { "LUFS:ON " } else { "LUFS:-- " },
            if m.snap.limiter_enabled { "LIM:ON" } else { "LIM:--" },
        ), tui_dim_style());
    }
}

fn tui_draw_footer(frame: loon::Frame&, area: loon::Rect, m: const TuiModel&) {
    let hints = match m.screen {
        EqAnalysis => "1-3 Tab | +/- Gain | [/] Q | ←/→ Freq | h Ph | A/E APO | p Pres | v Tap | q Quit",
        Visualizer => "1-3 Tab | Space Play | -/+ Vol | </> Rate | v Pre/Post-EQ | n/N Track | q Quit",
        QueueSources => "1-3 Tab | Tab Pane | Enter Open | J/K Move | x/X Del/Clr | {/} XF | q Quit",
    };
    let status = if m.status_len > 0 { kometa_ipc::ipc_text(m.status_msg, m.status_len) } else { "" };
    if status.len > 0 && area.width > 40 {
        let sw = min(area.width / 3, status.len as i32);
        let hw = max(0, area.width - sw - 2);
        loon::text(frame, loon::Rect { area.x, area.y, hw, 1 }, area.x, area.y, hints, tui_dim_style());
        loon::text(frame, loon::Rect { area.x + area.width - sw, area.y, sw, 1 }, area.x + area.width - sw, area.y, status, tui_accent_style());
    } else {
        loon::text(frame, area, area.x, area.y, hints, tui_dim_style());
    }
}
