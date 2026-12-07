// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// View 3 (`Queue & Sources`): Playlist queue window, Loon FilePicker,
// URL/M3U Editor, Dual-Deck/DSP toggles, and SignalGenerator controls.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa_ipc from "../ipc";

fn tui_repeat_label(r: u8) -> const u8[:] {
    if r == 1 { return "One"; }
    if r == 2 { return "All"; }
    return "Off";
}

fn tui_gen_label(k: i64) -> const u8[:] {
    if k == 1 { return "LogSweep"; }
    if k == 2 { return "WhiteNoise"; }
    if k == 3 { return "PinkNoise"; }
    return "Sine 1kHz";
}

fn tui_draw_queue_list(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let focused = m.q_focus == QueueSubFocus.QueueList;
    let rep_s = tui_repeat_label(m.snap.repeat_mode);
    let sh_s = if m.snap.shuffle { "Shuf:ON" } else { "Shuf:Off" };
    let title = str(" Queue (", m.snap.queue_count, ") [Rep:", rep_s, " ", sh_s, "] ");
    let box = loon::panel(frame, area, title[..], if focused { tui_cream_style() } else { tui_dim_style() });
    guard box.width >= 10 && box.height >= 2 else { return; }
    m.q_list_rect = box;

    let n = clamp(m.snap.queue_window_len, 0, kometa_ipc::SNAPSHOT_QUEUE_CAP);
    if n == 0 {
        loon::text(frame, box, box.x, box.y, "Queue empty. Pick a track or enter a URL.", tui_dim_style());
        return;
    }

    let vis_rows = max(1, box.height as i64);
    m.q_table.row = clamp(m.q_table.row, 0, n - 1);
    m.q_table.offset = clamp(m.q_table.offset, max(0, m.q_table.row - vis_rows + 1), min(m.q_table.row, max(0, n - vis_rows)));

    var dur_s: u8[>..] = [];
    for vr in min(vis_rows, n - m.q_table.offset) {
        let r = m.q_table.offset + vr;
        let abs_idx = m.snap.queue_window_start + r;
        let qv .= m.snap.queue_items[r];
        let is_cur = (abs_idx == m.snap.queue_idx);
        let is_sel = (r == m.q_table.row);
        let lbl = if qv.title_len > 0 {
            kometa_ipc::ipc_text(qv.title, qv.title_len)
        } else if qv.uri_len > 0 {
            kometa_ipc::ipc_text(qv.uri, qv.uri_len)
        } else {
            "(track)"
        };
        tui_fmt_mmss(qv.duration_ms, dur_s);
        let tag: u8[>..] = if qv.is_stream {
            " [LIVE]"
        } else if qv.duration_ms == 0 {
            " [--:--]"
        } else {
            str(" [", dur_s[..], "]")
        };
        let mark = if is_cur && is_sel { ">*" } else if is_cur { " *" } else if is_sel { "> " } else { "  " };
        let prefix = str(mark, abs_idx + 1, ". ");
        let max_lbl = max(4, box.width - prefix.len - tag.len);
        var lbl_fit: u8[>..] = [];
        if lbl.len <= max_lbl {
            lbl_fit.append(lbl);
        } else if max_lbl > 6 {
            lbl_fit.append("...");
            lbl_fit.append(lbl[(lbl.len - (max_lbl - 3))..]);
        } else {
            lbl_fit.append(lbl[..max_lbl]);
        }
        let pad_mid = max(0, box.width - prefix.len - lbl_fit.len - tag.len);
        var row_txt: u8[>..] = [];
        row_txt.append(prefix[..]);
        row_txt.append(lbl_fit[..]);
        for _ in pad_mid { row_txt.push(' '); }
        row_txt.append(tag[..]);
        let st = if is_sel && focused {
            loon::Style { fg: loon::rgb(0x0B1120), bg: loon::rgb(0x22D3EE), bold: true, .. }
        } else if is_cur {
            tui_ok_style()
        } else {
            tui_deck_style()
        };
        let rect = loon::Rect { box.x, box.y + (vr as i32), box.width, 1 };
        loon::fill(frame, rect, st);
        loon::text(frame, rect, box.x, rect.y, row_txt[..], st);
    }
}

fn tui_draw_sources_right(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    var rows: loon::Rect[>..] = [];
    let ed_h:  i32 = 3;
    let dsp_h: i32 = if area.height >= 14 { 6 } else { 4 };
    loon::split(area, loon::Axis.Vertical, [loon::flex(), loon::fixed(ed_h as! u16), loon::fixed(dsp_h as! u16)], rows);

    let f_picker = m.q_focus == QueueSubFocus.FileBrowser;
    let p_box = loon::panel(frame, rows[0], " File Browser (Enter Open | a Queue | B Cue) ", if f_picker { tui_cream_style() } else { tui_dim_style() });
    m.picker_rect = p_box;
    if !g_picker_ready { g_picker_ready = tui_open_cwd_picker(); }
    if p_box.width >= 6 && p_box.height >= 1 {
        loon::file_picker(frame, p_box, g_picker, if f_picker { tui_deck_style() } else { tui_dim_style() });
    }

    let f_url = m.q_focus == QueueSubFocus.UrlInput;
    let u_box = loon::panel(frame, rows[1], " Stream URL / .m3u8 (Enter Open) ", if f_url { tui_cream_style() } else { tui_dim_style() });
    m.url_rect = rows[1];
    if u_box.width >= 6 && u_box.height >= 1 {
        loon::editor_draw(frame, u_box, g_url_editor, loon::EditorOptions {
            placeholder: "http://host:port/radio.mp3 or .m3u8",
            focused:     f_url,
            style:       tui_surface_style(),
            ..
        });
    }

    let f_dsp = m.q_focus == QueueSubFocus.DspGen;
    let d_box = loon::panel(frame, rows[2], " DSP & SignalGenerator ", if f_dsp { tui_cream_style() } else { tui_dim_style() });
    m.dsp_rect = rows[2];
    guard d_box.width >= 10 && d_box.height >= 2 else { return; }
    let s .= m.snap;
    let curve_s = if s.crossfade_curve == 1 { "Lin" } else { "EqPow" };
    let l1 = str("[w]Pitch:", if s.pitch_preserve { "ON " } else { "OFF" }, " [l]Norm:", if s.lufs_norm { "ON " } else { "OFF" }, " [k]Lim:", if s.limiter_enabled { "ON" } else { "OFF" });
    let l2 = str("[t]Trim:", if s.silence_trim { "ON " } else { "OFF" }, " [c/{/}]XF:", s.crossfade_ms, "ms(", curve_s, ")");
    let l3 = str("[v]Tap:", if s.vis_tap_pre_eq { "Pre " } else { "Post" }, " [g/G]Gen:", tui_gen_label(m.selected_gen), if s.gen_active { "(RUN)" } else { "(STOP)" });
    loon::text(frame, d_box, d_box.x, d_box.y, l1[..], tui_deck_style());
    if d_box.height >= 2 {
        loon::text(frame, d_box, d_box.x, d_box.y + 1, l2[..], tui_deck_style());
    }
    if d_box.height >= 3 {
        loon::text(frame, d_box, d_box.x, d_box.y + 2, l3[..], if s.gen_active { tui_ok_style() } else { tui_deck_style() });
    }
    if d_box.height >= 4 {
        let cue_s = if s.cued_active { kometa_ipc::ipc_text(s.cued_title, s.cued_title_len) } else { "--" };
        let l4 = str("[o]Rec:", if s.recording { "ON " } else { "OFF" }, " [O]Clip(", s.clip_count, ") [W]Swap:", cue_s);
        let l4_st = if s.recording { tui_clip_style() } else if s.cued_active { tui_accent_style() } else { tui_deck_style() };
        loon::text(frame, d_box, d_box.x, d_box.y + 3, l4[..], l4_st);
    }
}

// Draws View 3 (`Queue & Sources`).
fn tui_draw_queue_view(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    if area.width >= 64 {
        var cols: loon::Rect[>..] = [];
        loon::split(area, loon::Axis.Horizontal, [loon::flex(5), loon::flex(5)], cols);
        tui_draw_queue_list(frame, cols[0], m);
        tui_draw_sources_right(frame, cols[1], m);
    } else {
        var rows: loon::Rect[>..] = [];
        loon::split(area, loon::Axis.Vertical, [loon::flex(4), loon::flex(6)], rows);
        tui_draw_queue_list(frame, rows[0], m);
        tui_draw_sources_right(frame, rows[1], m);
    }
}
