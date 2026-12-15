// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Spotify-style Focus / Expanded Cover Screen for `kometa-tui`.
namespace kometa_tui;

import std;
import loon from "nicodes/loon@v0.7.1";
import kometa from "..";
import kometa_ipc from "../ipc";

fn tui_focus_tint_text_style(base: loon::Style, backdrop_bg: loon::Color, is_bold: bool = false) -> loon::Style {
    var st = base;
    st.bg = backdrop_bg;
    st.bold = is_bold;
    return st;
}

fn tui_focus_centered_text(
    frame: loon::Frame&,
    area:  loon::Rect,
    y:     i32,
    txt:   const u8[:],
    st:    loon::Style,
) {
    guard area.width >= 2 && y >= area.y && y < area.y + area.height && txt.len > 0 else { return; }
    var fit: u8[..512] = [];
    tui_utf8_truncate_dots(txt, area.width, fit);
    let cols = tui_utf8_display_width(fit[..]) as i32;
    let tx = area.x + max(0, (area.width - cols) / 2);
    loon::text(frame, loon::Rect { area.x, y, area.width, 1 }, tx, y, fit[..], st);
}

// Builds `UiTransportState` for `ui_transport_bar`, enforcing `ext_actions_mask` when `ext_active`.
fn tui_focus_transport_state(s: const kometa_ipc::DaemonStateSnapshot&) -> UiTransportState {
    if s.ext_active {
        let rep_ui: u8 = if s.ext_repeat == kometa_ipc::PLUGIN_REPEAT_TRACK {
            1
        } else if s.ext_repeat == kometa_ipc::PLUGIN_REPEAT_CONTEXT {
            2
        } else {
            0
        };
        let play_mask = kometa_ipc::PLUGIN_ACT_PLAY | kometa_ipc::PLUGIN_ACT_PAUSE | kometa_ipc::PLUGIN_ACT_TOGGLE;
        return UiTransportState {
            playing:     s.playing,
            paused:      s.paused,
            shuffle:     s.ext_shuffle,
            repeat_mode: rep_ui,
            can_prev:    (s.ext_actions_mask & kometa_ipc::PLUGIN_ACT_PREV) != 0,
            can_play:    (s.ext_actions_mask & play_mask) != 0,
            can_next:    (s.ext_actions_mask & kometa_ipc::PLUGIN_ACT_NEXT) != 0,
            can_shuffle: (s.ext_actions_mask & kometa_ipc::PLUGIN_ACT_SHUFFLE) != 0,
            can_repeat:  (s.ext_actions_mask & kometa_ipc::PLUGIN_ACT_REPEAT) != 0,
        };
    }
    return UiTransportState {
        playing:     s.playing,
        paused:      s.paused,
        shuffle:     s.shuffle,
        repeat_mode: s.repeat_mode,
        can_prev:    true,
        can_play:    true,
        can_next:    true,
        can_shuffle: true,
        can_repeat:  true,
    };
}

// Renders the dedicated Focus / Expanded Cover Screen into `area`.
fn tui_draw_focus_view(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    guard area.width >= 20 && area.height >= 8 else { return; }
    let s .= m.snap;
    cover_sync_for_model(m, g_cover_cache);
    let tag .= g_cover_cache.tag;

    let bg_st = cover_tint_style(g_cover_cache, tui_deck_style());
    loon::fill(frame, area, bg_st);
    let backdrop = bg_st.bg;

    let title_st = tui_focus_tint_text_style(g_ui_styles.border_active, backdrop, true);
    let artist_st = tui_focus_tint_text_style(g_ui_styles.accent, backdrop, false);
    let album_st = tui_focus_tint_text_style(g_ui_styles.deck, backdrop, false);
    let dim_st = tui_focus_tint_text_style(g_ui_styles.dim, backdrop, false);

    // Top navigation bar: [< Back] ... [Attribution] ... [P] Sources [Device]
    let top_y = area.y;
    m.focus_back_rect = ui_button(
        frame, loon::Rect { area.x + 1, top_y, min(12, area.width - 2), 1 },
        "focus_back", "< Back", g_ui_hits, false, false, false, "accent",
    );

    var right_x = area.x + area.width - 1;
    let dev_raw = if s.ext_active && s.ext_device_name_len > 0 {
        kometa_ipc::ipc_text(s.ext_device_name, s.ext_device_name_len)
    } else if s.out_dev_id_len > 0 {
        kometa_ipc::ipc_text(s.out_dev_id, s.out_dev_id_len)
    } else {
        ""
    };
    var dev_fit: u8[..24] = [];
    if dev_raw.len > 0 {
        tui_utf8_truncate_dots(dev_raw, 14, dev_fit);
    }
    let dev_lbl: u8[>..] = if dev_fit.len > 0 { str("[Device: ", dev_fit[..], "]") } else { "[Device]" };
    let dev_w = loon::text_width(dev_lbl[..]) as i32;
    if right_x - dev_w > m.focus_back_rect.x + m.focus_back_rect.width + 2 {
        let dx = right_x - dev_w;
        m.focus_device_rect = ui_draw_interactive_chip(
            frame, loon::Rect { dx, top_y, dev_w, 1 }, "focus_device", dev_lbl[..],
            UiHitRole.Pill, g_ui_hits, false, false, false, "default", 0, 0,
        );
        right_x = dx - 1;
    }
    if m.tab_sources_rect.width == 0 {
        let src_lbl = "[P] Sources";
        let src_w = src_lbl.len as i32;
        if right_x - src_w > m.focus_back_rect.x + m.focus_back_rect.width + 2 {
            let sx = right_x - src_w;
            m.focus_sources_rect = ui_draw_interactive_chip(
                frame, loon::Rect { sx, top_y, src_w, 1 }, "focus_sources", src_lbl,
                UiHitRole.Pill, g_ui_hits, m.show_sources_drawer, false, false,
                if s.ext_active { "ok" } else { "accent" }, 0, 0,
            );
            right_x = sx - 1;
        }
    }

    if s.ext_active && right_x - (m.focus_back_rect.x + m.focus_back_rect.width) >= 16 {
        let attr_lbl = if s.ext_attrib_label_len > 0 {
            kometa_ipc::ipc_text(s.ext_attrib_label, s.ext_attrib_label_len)
        } else if s.ext_name_len > 0 {
            kometa_ipc::ipc_text(s.ext_name, s.ext_name_len)
        } else {
            "External"
        };
        let aw = min(20, right_x - (m.focus_back_rect.x + m.focus_back_rect.width) - 2);
        let ax = m.focus_back_rect.x + m.focus_back_rect.width + max(1, (right_x - (m.focus_back_rect.x + m.focus_back_rect.width) - aw) / 2);
        let _ = ui_badge(frame, loon::Rect { ax, top_y, aw, 1 }, attr_lbl, "ok");
    }

    // Reserve rows below artwork cleanly depending on available height.
    let show_alb = area.height >= 14;
    let show_spec = area.height >= 16;
    let show_vol = area.height >= 15;
    let pad_rows:    i32 = if area.height >= 22 { 2 } else { 0 };
    let bottom_rows: i32 = 4 + (if show_alb { 1 } else { 0 }) + (if show_spec { 1 } else { 0 }) + (if show_vol { 1 } else { 0 }) + pad_rows;
    let top_pad:     i32 = if area.height >= 22 { 1 } else { 0 };

    let art_avail_h = area.height - 1 - top_pad - bottom_rows;
    var cur_y = area.y + 1 + top_pad;
    if art_avail_h >= 4 && area.width >= 24 {
        let art_h = clamp(art_avail_h, 4, 18);
        let art_w = clamp(art_h * 2, 8, min(40, area.width - 6));
        let art_x = area.x + max(0, (area.width - art_w) / 2);
        let art_r = loon::Rect { art_x, cur_y, art_w, art_h };
        tui_cover_draw_from_cache(frame, art_r, g_cover_cache, s.playing && !s.paused, m.ui_tick, g_cover_surface);
        cur_y += art_h + (if area.height >= 22 { 1 } else { 0 });
    }

    let content_w = min(area.width - 4, 84);
    let content_x = area.x + max(0, (area.width - content_w) / 2);
    let meta_rect = loon::Rect { content_x, cur_y, max(4, content_w), max(1, area.y + area.height - cur_y) };

    // Track Title (marquee on overflow)
    let title_src = tui_track_effective_title(s, tag);
    var title_fit: u8[..512] = [];
    tui_marquee_window(title_src, max(1, content_w as i64), m.ui_tick, m.title_marquee_gen, title_fit);
    tui_focus_centered_text(frame, meta_rect, cur_y, title_fit[..], title_st);
    cur_y += 1;

    // Artist
    let artist_src = tui_track_effective_artist(s, tag);
    tui_focus_centered_text(frame, meta_rect, cur_y, artist_src, artist_st);
    cur_y += 1;

    // Album (Year)
    if show_alb && cur_y < area.y + area.height - 3 {
        var alb_s: u8[>..] = [];
        tui_track_effective_album_year(s, tag, alb_s);
        tui_focus_centered_text(frame, meta_rect, cur_y, alb_s[..], album_st);
        cur_y += 1;
    }

    // Audio Spec badge + External Attribution URL/Notice
    if show_spec && cur_y < area.y + area.height - 3 {
        var spec: u8[>..] = [];
        tui_track_effective_audio_spec(s, tag, spec);
        var full_spec: u8[>..] = [];
        full_spec.append(spec[..]);
        if s.ext_active && s.ext_attrib_url_len > 0 {
            full_spec.append(" · ");
            full_spec.append(kometa_ipc::ipc_text(s.ext_attrib_url, s.ext_attrib_url_len));
        } else if s.ext_active && s.ext_notice_len > 0 {
            full_spec.append(" · ");
            full_spec.append(kometa_ipc::ipc_text(s.ext_notice, s.ext_notice_len));
        }
        var spec_fit: u8[..256] = [];
        tui_utf8_truncate_dots(full_spec[..], max(6, content_w - 4), spec_fit);
        let sw = min(content_w, (loon::text_width(spec_fit[..]) as i32) + 2);
        let sx = area.x + max(0, (area.width - sw) / 2);
        let _ = ui_badge(frame, loon::Rect { sx, cur_y, sw, 1 }, spec_fit[..], if s.ext_active { "ok" } else { "accent" });
        cur_y += 1;
    }

    if pad_rows >= 2 && cur_y < area.y + area.height - 3 {
        cur_y += 1;
    }

    // Wide interactive seek timeline (`pos / dur`)
    if cur_y < area.y + area.height - 1 {
        let pos_ms = model_effective_pos_ms(m);
        let dur_ms = model_effective_dur_ms(m);
        var pos_s: u8[>..] = [];
        var dur_s: u8[>..] = [];
        tui_fmt_mmss(pos_ms, pos_s);
        tui_fmt_mmss(dur_ms, dur_s);

        let bar_w = min(area.width - 4, 72);
        let bar_x = area.x + max(0, (area.width - bar_w) / 2);
        let lbl_l = pos_s[..];
        let lbl_r = if s.is_live { "LIVE" } else { dur_s[..] };
        let lw = lbl_l.len as i32;
        let rw = lbl_r.len as i32;
        let gw = max(4, bar_w - lw - rw - 2);

        loon::text(frame, area, bar_x, cur_y, lbl_l, dim_st);
        let gx = bar_x + lw + 1;
        let g_rect = loon::Rect { gx, cur_y, gw, 1 };
        m.focus_seek_rect = g_rect;
        let can_seek = model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_SEEK);
        let _ = g_ui_hits.add(g_rect, "focus_seek", UiHitRole.Slider, 0, 0, can_seek);

        let frac = if s.is_live {
            if s.playing { 1.0 } else { 0.0 }
        } else if dur_ms > 0 {
            clamp((pos_ms * 1.0) / (dur_ms * 1.0), 0.0, 1.0)
        } else {
            0.0
        };
        var fill_seek_st = g_ui_styles.accent;
        fill_seek_st.bg = bg_st.bg;
        loon::line_gauge(frame, g_rect, frac, loon::LineGauge {
            style:    bg_st,
            filled:   if can_seek { fill_seek_st } else { dim_st },
            unfilled: dim_st,
            label:    "",
            ..
        });
        loon::text(frame, area, gx + gw + 1, cur_y, lbl_r, dim_st);
        cur_y += 1;
    }

    // Centered ui_transport_bar over the tinted backdrop without opaque black row fill.
    if cur_y < area.y + area.height {
        let tstate = tui_focus_transport_state(s);
        let _ = ui_transport_bar(frame, loon::Rect { area.x + 1, cur_y, area.width - 2, 1 }, tstate, g_ui_hits, UiTransportBackdrop.Transparent);
        cur_y += 1;
    }

    // Volume bar (ext_volume when external, s.volume when local; line_gauge renders the % value).
    if show_vol && cur_y < area.y + area.height {
        let can_vol = model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_VOLUME);
        let vol_pct: i64 = if s.ext_active {
            clamp(s.ext_volume as i64, 0, 100)
        } else {
            clamp((s.volume * 100.0 + 0.5) as! i64, 0, 200)
        };
        let vol_max: f64 = if s.ext_active { 100.0 } else { 200.0 };
        let vw = min(area.width - 6, 44);
        let vx = area.x + max(0, (area.width - vw) / 2);
        let v_lbl = "Vol:";
        loon::text(frame, area, vx, cur_y, v_lbl, dim_st);
        let gauge_x = vx + (v_lbl.len as i32) + 1;
        let gauge_w = max(4, vw - (v_lbl.len as i32) - 1);
        let vr = loon::Rect { gauge_x, cur_y, gauge_w, 1 };
        m.focus_vol_rect = vr;
        let _ = g_ui_hits.add(vr, "focus_vol", UiHitRole.Slider, 0, 0, can_vol);
        var fill_vol_st = g_ui_styles.ok;
        fill_vol_st.bg = bg_st.bg;
        loon::line_gauge(frame, vr, clamp(vol_pct / vol_max, 0.0, 1.0), loon::LineGauge {
            style:    bg_st,
            filled:   if can_vol { fill_vol_st } else { dim_st },
            unfilled: dim_st,
            label:    "",
            ..
        });
    }
}

fn tui_focus_seek_at(m: TuiModel&, mx: i32) -> bool {
    guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_SEEK) else {
        model_set_status(m, "Seek disabled by active source");
        return false;
    }
    let dur_ms = model_effective_dur_ms(m);
    guard dur_ms > 0 && m.focus_seek_rect.width >= 2 else { return false; }
    let rel = mx - m.focus_seek_rect.x;
    let frac = clamp((rel * 1.0) / ((m.focus_seek_rect.width - 1) * 1.0), 0.0, 1.0);
    let target_ms = (frac * (dur_ms * 1.0) + 0.5) as! i64;
    if m.snap.ext_active {
        m.snap.ext_pos_ms = target_ms as! u64;
        m.snap.ext_sync_mono_ms = model_now_mono_ms(m);
    } else {
        m.snap.position_ms = target_ms as! u64;
        m.vis.position_ms = m.snap.position_ms;
    }
    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SeekAbsMs, arg_i64: target_ms, .. });
    return true;
}

fn tui_focus_vol_at(m: TuiModel&, mx: i32) -> bool {
    guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_VOLUME) else {
        model_set_status(m, "Volume disabled by active source");
        return false;
    }
    guard m.focus_vol_rect.width >= 2 else { return false; }
    let rel = mx - m.focus_vol_rect.x;
    let frac = clamp((rel * 1.0) / ((m.focus_vol_rect.width - 1) * 1.0), 0.0, 1.0);
    if m.snap.ext_active {
        let pct = clamp((frac * 100.0 + 0.5) as! i64, 0, 100);
        m.snap.ext_volume = pct as! u8;
        m.snap.volume = pct / 100.0;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: m.snap.volume, .. });
    } else {
        let next_v = clamp(frac * 2.0, 0.0, 2.0);
        m.snap.volume = next_v;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: next_v, .. });
    }
    return true;
}

fn tui_handle_focus_hit(m: TuiModel&, hit_id: const u8[:], mx: i32) -> loon_terminal::LoopAction {
    if hit_id == "focus_back" {
        m.show_focus = false;
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "focus_sources" {
        tui_open_sources_drawer(m, SourcesDrawerFocus.SourcesList);
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "focus_device" {
        tui_open_sources_drawer(m, SourcesDrawerFocus.DevicesList);
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "focus_seek" {
        m.mouse_drag = MouseDragTarget.FocusSeek;
        let _ = tui_focus_seek_at(m, mx);
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "focus_vol" {
        m.mouse_drag = MouseDragTarget.FocusVol;
        let _ = tui_focus_vol_at(m, mx);
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "transport_play" {
        if model_ext_allows_play_toggle(m) {
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Toggle, .. });
        } else {
            model_set_status(m, "Play/Pause disabled by active source");
        }
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "transport_prev" {
        if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_PREV) {
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Prev, .. });
        } else {
            model_set_status(m, "Prev disabled by active source");
        }
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "transport_next" {
        if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_NEXT) {
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Next, .. });
        } else {
            model_set_status(m, "Next disabled by active source");
        }
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "transport_shuffle" {
        if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_SHUFFLE) {
            if m.snap.ext_active {
                m.snap.ext_shuffle = !m.snap.ext_shuffle;
                tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetShuffle, arg_bool: m.snap.ext_shuffle, .. });
            } else {
                m.snap.shuffle = !m.snap.shuffle;
                tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetShuffle, arg_bool: m.snap.shuffle, .. });
            }
        } else {
            model_set_status(m, "Shuffle disabled by active source");
        }
        return loon_terminal::LoopAction.Draw;
    }
    if hit_id == "transport_repeat" {
        if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_REPEAT) {
            if m.snap.ext_active {
                let next_ext = (m.snap.ext_repeat + 1) % 3;
                m.snap.ext_repeat = next_ext;
                let wire_rep: u8 = if next_ext == kometa_ipc::PLUGIN_REPEAT_TRACK {
                    1
                } else if next_ext == kometa_ipc::PLUGIN_REPEAT_CONTEXT {
                    2
                } else {
                    0
                };
                tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetRepeat, arg_u8: wire_rep, .. });
            } else {
                m.snap.repeat_mode = (m.snap.repeat_mode + 1) % 3;
                tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetRepeat, arg_u8: m.snap.repeat_mode, .. });
            }
        } else {
            model_set_status(m, "Repeat disabled by active source");
        }
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_handle_focus_key(m: TuiModel&, key: loon_terminal::Key) -> loon_terminal::LoopAction {
    let ch = tui_hotkey(key);
    if key.code == loon_terminal::KeyCode.Escape || ch == 'f' || ch == 'F' {
        m.show_focus = false;
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Left || key.code == loon_terminal::KeyCode.Right {
        if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_SEEK) {
            let ms: i64 = if key.code == loon_terminal::KeyCode.Left { -5000 } else { 5000 };
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SeekRelMs, arg_i64: ms, .. });
        } else {
            model_set_status(m, "Seek disabled by active source");
        }
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 's' {
        return tui_handle_focus_hit(m, "transport_shuffle", 0);
    }
    if ch == 'r' {
        return tui_handle_focus_hit(m, "transport_repeat", 0);
    }
    return loon_terminal::LoopAction.Wait;
}
