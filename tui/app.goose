// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Main Loon paint/update callbacks and generic `tui_run` loop for live TTY and `loon_test::Session`.
namespace kometa_tui;

import std;
import loon from "nicodes/loon@v0.7.1";
import kometa_ipc from "../ipc";

const TUI_TIMER_ID: i32 = 1;

// Renders the complete responsive `kometa-tui` interface into `frame`.
fn tui_paint(m: TuiModel&, frame: loon::Frame&) {
    m.last_area_w = frame.area.width;
    m.last_area_h = frame.area.height;
    m.eq_plot_rect = loon::Rect { .. };
    m.eq_mode_rect = loon::Rect { .. };
    m.eq_preamp_rect = loon::Rect { .. };
    m.eq_body_rect = loon::Rect { .. };
    m.eq_preset_bar_rect = loon::Rect { .. };
    m.eq_view_rect = loon::Rect { .. };
    m.eq_div_rect = loon::Rect { .. };
    m.eq_fader_y0 = 0;
    m.eq_fader_h = 0;
    m.seek_rect = loon::Rect { .. };
    for ti in 3 { m.tab_rects[ti] = loon::Rect { .. }; }
    m.tab_focus_rect = loon::Rect { .. };
    m.tab_sources_rect = loon::Rect { .. };
    m.tape_btn_rect = loon::Rect { .. };
    m.help_btn_rect = loon::Rect { .. };
    m.vol_rect = loon::Rect { .. };
    m.rate_rect = loon::Rect { .. };
    m.eq_footer_rect = loon::Rect { .. };
    m.eq_add_btn_rect = loon::Rect { .. };
    m.num_rect = loon::Rect { .. };
    m.meter_mode_rect = loon::Rect { .. };
    m.zen_btns_rect = loon::Rect { .. };
    m.q_view_rect = loon::Rect { .. };
    m.q_div_rect = loon::Rect { .. };
    m.q_right_rect = loon::Rect { .. };
    m.q_rdiv_rect = loon::Rect { .. };
    m.q_list_rect = loon::Rect { .. };
    m.q_pl_rect = loon::Rect { .. };
    m.q_pl_list_rect = loon::Rect { .. };
    m.q_pl_new_rect = loon::Rect { .. };
    m.q_pl_load_rect = loon::Rect { .. };
    m.q_pl_save_rect = loon::Rect { .. };
    m.q_pl_del_rect = loon::Rect { .. };
    m.q_cover_rect = loon::Rect { .. };
    m.focus_seek_rect = loon::Rect { .. };
    m.focus_vol_rect = loon::Rect { .. };
    m.focus_back_rect = loon::Rect { .. };
    m.focus_sources_rect = loon::Rect { .. };
    m.focus_device_rect = loon::Rect { .. };
    m.pl_modal_rect = loon::Rect { .. };
    m.sources_modal_rect = loon::Rect { .. };
    g_ui_hits.clear();
    m.q_rep_rect = loon::Rect { .. };
    m.q_shuf_rect = loon::Rect { .. };
    m.q_dsp_btn_rect = loon::Rect { .. };
    m.q_browser_rect = loon::Rect { .. };
    m.q_path_rect = loon::Rect { .. };
    m.q_drives_btn_rect = loon::Rect { .. };
    m.q_music_btn_rect = loon::Rect { .. };
    m.q_home_btn_rect = loon::Rect { .. };
    m.q_all_btn_rect = loon::Rect { .. };
    m.q_dsp_modal_rect = loon::Rect { .. };
    m.q_dsp_close_rect = loon::Rect { .. };
    for ci in 12 { m.q_dsp_ctrl_rects[ci] = loon::Rect { .. }; }
    m.picker_rect = loon::Rect { .. };
    m.url_rect = loon::Rect { .. };
    m.dsp_rect = loon::Rect { .. };
    m.vis_picker_rect = loon::Rect { .. };
    tui_theme_sync_ui(m);
    loon::fill(frame, frame.area, tui_deck_style());
    if frame.area.width < 20 || frame.area.height < 8 {
        loon::text(frame, frame.area, 0, 0, "Terminal too small", tui_cream_style());
        return;
    }

    var rows: loon::Rect[>..] = [];
    loon::split(frame.area, loon::Axis.Vertical, [loon::fixed(2), loon::fixed(1), loon::flex(), loon::fixed(1)], rows);
    tui_draw_header(frame, rows[0], m);
    tui_draw_tabs(frame, rows[1], m);

    var main_area = rows[2];
    var rail_rect = loon::Rect { .. };
    let show_rail = !m.zen_cassette && !m.show_help && !m.show_focus && frame.area.width >= 90 && m.vis_layout.show_meter_rail;
    if show_rail {
        let rail_w = clamp(m.vis_layout.meter_rail_width, VIS_METER_RAIL_MIN, VIS_METER_RAIL_MAX);
        var cols: loon::Rect[>..] = [];
        loon::split(rows[2], loon::Axis.Horizontal, [loon::flex(), loon::fixed(rail_w)], cols);
        main_area = cols[0];
        rail_rect = cols[1];
        tui_draw_meter_rail(frame, rail_rect, m);
    }

    if m.show_help || m.show_welcome || m.show_vis_picker || m.zen_cassette || m.show_focus || m.show_sources_drawer || m.show_presets || m.show_apo_drawer || m.screen != TuiScreen.EqAnalysis {
        m.num_edit = NumEditTarget.None;
        m.num_pristine = false;
    }

    m.vis_layout.divider_count = 0;
    if m.show_help {
        tui_draw_help_overlay(frame, main_area, m);
    } else if m.show_welcome {
        tui_draw_welcome_overlay(frame, main_area, m);
    } else if m.zen_cassette {
        tui_draw_cassette_zen(frame, main_area, m);
    } else if m.show_focus {
        tui_draw_focus_view(frame, main_area, m);
    } else {
        match m.screen {
            EqAnalysis => { tui_draw_eq_view(frame, main_area, m); },
            Visualizer => { tui_draw_vis_view(frame, main_area, m); },
            QueueSources => { tui_draw_queue_view(frame, main_area, m); },
        }
        if show_rail {
            vis_layout_set_rail_divider(m.vis_layout, rail_rect);
        }
    }
    if m.show_vis_picker && !m.show_help && !m.show_welcome {
        tui_draw_vis_picker_modal(frame, main_area, m);
    }
    if m.show_sources_drawer && !m.show_help && !m.show_welcome {
        tui_draw_sources_drawer(frame, rows[2], m);
    }

    tui_draw_footer(frame, rows[3], m);
}

fn tui_drain_ws_queues(m: TuiModel&) -> bool {
    var dirty = false;
    loop {
        let st, ok_st = qpoll<TuiWsStatusMsg>();
        if !ok_st { break; }
        m.connected = st.connected;
        model_set_status(m, if st.connected { "Connected" } else { "Reconnecting..." });
        dirty = true;
    }
    var has_snap = false;
    var latest_snap = kometa_ipc::DaemonStateSnapshot { .. };
    loop {
        let sm, ok_sm = qpoll<TuiWsStateMsg>();
        if !ok_sm { break; }
        latest_snap = sm.snap;
        has_snap = true;
    }
    if has_snap {
        model_sync_snapshot(m, latest_snap);
        dirty = true;
    }
    loop {
        let vm, ok_vm = qpoll<TuiWsVisMsg>();
        if !ok_vm { break; }
        if m.snap.playing {
            model_sync_vis(m, vm.vis);
        }
        dirty = true;
    }
    loop {
        let qm, ok_qm = qpoll<TuiWsQueueMsg>();
        if !ok_qm { break; }
        if tui_queue_sync_text(qm.queue) {
            dirty = true;
        }
    }
    loop {
        let pm, ok_pm = qpoll<TuiWsPlaylistsMsg>();
        if !ok_pm { break; }
        model_sync_playlists(m, pm.playlists);
        dirty = true;
    }
    loop {
        let uim, ok_ui = qpoll<TuiWsPluginUiMsg>();
        if !ok_ui { break; }
        m.plugin_ui = uim.ui;
        dirty = true;
    }
    if cover_worker_poll_into(m, g_cover_cache) {
        dirty = true;
    }
    if has_snap && m.snap.ext_active && m.snap.ext_cover_url_len > 0 && !m.offline_mode {
        let cov_url = kometa_ipc::ipc_text(m.snap.ext_cover_url[..], m.snap.ext_cover_url_len);
        let cached_url = kometa_ipc::ipc_text(g_cover_cache.uri[..], g_cover_cache.uri_len);
        if cov_url != cached_url {
            let _ = cover_worker_request(m, cov_url);
        }
    }
    if has_snap && !m.snap.playing {
        m.vis = kometa_ipc::DaemonVisPacket { .. };
        model_clear_gonio(m);
        model_clear_vis_hist(m);
        m.clip_hold_l = 0;
        m.clip_hold_r = 0;
        m.lim_hold = 0;
    }
    return dirty;
}

fn tui_update(
    m:       TuiModel&,
    _ctx:    loon_terminal::EventLoop&,
    event:   loon_terminal::Event,
    payload: const u8[:],
) -> loon_terminal::LoopAction {
    match event {
        Tick _tk => {
            m.tick_count += 1;
            m.ui_tick += 1;
            var decayed = false;
            if m.snap.playing && !m.snap.paused {
                m.reel_phase += 0.35 * clamp(m.snap.playback_rate, 0.25, 4.0);
                if m.reel_phase >= 8000.0 { m.reel_phase -= 8000.0; }
                m.vis_tick += 1;
                decayed = true;
            } else if !m.snap.playing && m.vis.playing && !m.vis.paused {
                m.vis_tick += 1;
                decayed = true;
            }
            if m.screen == TuiScreen.QueueSources
                || m.show_focus
                || m.snap.ext_active
                || m.snap.title_len > 12
                || m.snap.icy_title_len > 12
                || m.snap.uri_len > 12
            {
                decayed = true;
            }
            if m.clip_hold_l > 0 { m.clip_hold_l -= 1; if m.clip_hold_l == 0 { decayed = true; } }
            if m.clip_hold_r > 0 { m.clip_hold_r -= 1; if m.clip_hold_r == 0 { decayed = true; } }
            if m.lim_hold > 0 { m.lim_hold -= 1; if m.lim_hold == 0 { decayed = true; } }
            if m.status_ttl > 0 {
                m.status_ttl -= 1;
                if m.status_ttl == 0 && m.status_len > 0 {
                    m.status_len = 0;
                    decayed = true;
                }
            }
            let got = tui_drain_ws_queues(m);
            if m.vis_layout.dirty_save && m.vis_cfg_len > 0 {
                if m.vis_layout.save_dirty_tick == 0 {
                    m.vis_layout.save_dirty_tick = m.tick_count;
                } else if m.tick_count >= m.vis_layout.save_dirty_tick && (m.tick_count - m.vis_layout.save_dirty_tick) >= 15 {
                    model_save_prefs_to_layout(m);
                    let _ = vis_layout_save_json(m.vis_layout, m.vis_cfg_path[..m.vis_cfg_len]);
                    m.vis_layout.dirty_save = false;
                    m.vis_layout.save_dirty_tick = 0;
                }
            }
            return if got || decayed { loon_terminal::LoopAction.Draw } else { loon_terminal::LoopAction.Wait };
        },
        _ => {
            return tui_handle_event(m, event, payload);
        },
    }
}

// Runs the TUI event loop cleanly against either `loon_backend::Session` or `loon_test::Session`.
fn tui_run<Session>(session: Session&, model: TuiModel&, tick_ms: i32 = 33) -> bool {
    tui_widgets_init();
    tui_ws_drain_queues();
    var ctx = loon_terminal::EventLoop { .. };
    guard loon_terminal::set_timer(ctx, TUI_TIMER_ID, max(5, tick_ms), true) else { return false; }

    var has_ws = false;
    var ws_tid: i64 = 0;
    var has_cov = false;
    var cov_tid: i64 = 0;
    if !model.offline_mode {
        if model.api_token_len == 0 {
            let _ = tui_sync_daemon_token(model, kometa_ipc::ipc_text(model.data_dir[..], model.data_dir_len));
        }
        cov_tid = cover_worker_start();
        has_cov = cov_tid != 0;
    }
    if !model.offline_mode && model.port > 0 {
        let _ = tui_http_get_presets(model.port, model.presets);
        ws_tid = thread_spawn(tui_ws_worker, TuiWsArgs {
            port:      model.port,
            token:     model.api_token,
            token_len: model.api_token_len,
        });
        has_ws = true;
    }
    defer {
        if has_ws {
            let _ = tui_ws_request_stop();
            let _ = thread_wait(ws_tid);
        }
        if has_cov {
            cover_worker_stop(cov_tid);
        }
        if model.vis_layout.dirty_save && model.vis_cfg_len > 0 {
            model_save_prefs_to_layout(model);
            let _ = vis_layout_save_json(model.vis_layout, model.vis_cfg_path[..model.vis_cfg_len]);
            model.vis_layout.dirty_save = false;
        }
        tui_ws_drain_queues();
        cover_worker_drain_queues();
    };

    return loon_terminal::run_loop(session, model, ctx, tui_update, tui_paint);
}
