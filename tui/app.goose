// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Main Loon paint/update callbacks and generic `tui_run` loop for live TTY and `loon_test::Session`.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa_ipc from "../ipc";

const TUI_TIMER_ID: i32 = 1;

// Renders the complete responsive `kometa-tui` interface into `frame`.
fn tui_paint(m: TuiModel&, frame: loon::Frame&) {
    m.last_area_w = frame.area.width;
    m.last_area_h = frame.area.height;
    if frame.area.width < 20 || frame.area.height < 8 {
        loon::text(frame, frame.area, 0, 0, "Terminal too small");
        return;
    }

    var rows: loon::Rect[>..] = [];
    loon::split(frame.area, loon::Axis.Vertical, [loon::fixed(2), loon::fixed(1), loon::flex(), loon::fixed(1)], rows);
    tui_draw_header(frame, rows[0], m);
    tui_draw_tabs(frame, rows[1], m);

    var main_area = rows[2];
    if frame.area.width >= 90 {
        var cols: loon::Rect[>..] = [];
        loon::split(rows[2], loon::Axis.Horizontal, [loon::flex(), loon::fixed(22)], cols);
        main_area = cols[0];
        tui_draw_meter_rail(frame, cols[1], m);
    }

    match m.screen {
        EqAnalysis => { tui_draw_eq_view(frame, main_area, m); },
        Visualizer => { tui_draw_vis_view(frame, main_area, m); },
        QueueSources => { tui_draw_queue_view(frame, main_area, m); },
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
        m.vis = vm.vis;
        if vm.vis.clip_l { m.clip_hold_l = 40; }
        if vm.vis.clip_r { m.clip_hold_r = 40; }
        dirty = true;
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
            var decayed = false;
            if m.clip_hold_l > 0 { m.clip_hold_l -= 1; if m.clip_hold_l == 0 { decayed = true; } }
            if m.clip_hold_r > 0 { m.clip_hold_r -= 1; if m.clip_hold_r == 0 { decayed = true; } }
            if m.status_ttl > 0 {
                m.status_ttl -= 1;
                if m.status_ttl == 0 && m.status_len > 0 {
                    m.status_len = 0;
                    decayed = true;
                }
            }
            let got = tui_drain_ws_queues(m);
            return if got || decayed { loon_terminal::LoopAction.Draw } else { loon_terminal::LoopAction.Wait };
        },
        _ => {
            return tui_handle_event(m, event, payload);
        },
    }
}

// Runs the TUI event loop cleanly against either `loon_native::Session` or `loon_test::Session`.
fn tui_run<Session>(session: Session&, model: TuiModel&, tick_ms: i32 = 33) -> bool {
    tui_widgets_init();
    tui_ws_drain_queues();
    var ctx = loon_terminal::EventLoop { .. };
    guard loon_terminal::set_timer(ctx, TUI_TIMER_ID, max(5, tick_ms), true) else { return false; }

    var has_ws = false;
    var ws_tid: i64 = 0;
    if !model.offline_mode && model.port > 0 {
        let _ = tui_http_get_presets(model.port, model.presets);
        ws_tid = thread_spawn(tui_ws_worker, TuiWsArgs { port: model.port });
        has_ws = true;
    }
    defer {
        if has_ws {
            let _ = tui_ws_request_stop();
            let _ = thread_wait(ws_tid);
        }
        tui_ws_drain_queues();
    };

    return loon_terminal::run_loop(session, model, ctx, tui_update, tui_paint);
}
