// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose reactive UI state model and local EQ frequency-response cache for `kometa-tui`.
// Note: No nested `root struct` fields and no module-level non-flat globals here so
// `tui/client.goose`'s `thread_fn` stays cleanly isolated.
namespace kometa_tui;

import std;
import json;
import loon from "../vendor/loon";
import kometa from "..";
import kometa_ipc from "../ipc";

const TUI_EQ_CURVE_POINTS:    i64 = 128;
const TUI_GONIO_TRAIL_FRAMES: i64 = 8;
const TUI_GONIO_FRAME_PTS:    i64 = 32;
const TUI_ZEN_BAR_W_CORE:     i32 = 47;
const TUI_ZEN_BAR_W:          i32 = 64;

// Shared button coordinates for Tab 1 Preset Strip (`[Flat] [Warm] [Vocal] [Bass] [Radio] │ [Byp:--] [Auto:--] │ [m:Param]`).
const TUI_EQ_PILL_X0: i32[8] = [0, 7, 14, 22, 29, 39, 48, 60];
const TUI_EQ_PILL_X1: i32[8] = [6, 13, 21, 28, 36, 47, 57, 69];

// Shared button coordinates inside `m.zen_btns_rect` (`[<< Prev ] [Space Play/Pause] [v Tap] [>> Next] [o REC] [O Clip]`).
const TUI_ZEN_BTN_X0: i32[6] = [0, 11, 30, 38, 48, 56];
const TUI_ZEN_BTN_X1: i32[6] = [10, 29, 37, 47, 55, 64];

enum TuiScreen {
    EqAnalysis,
    Visualizer,
    QueueSources,
}

enum EqSubFocus {
    BandEdit,
    Presets,
    ApoImport,
}

enum QueueSubFocus {
    QueueList,
    Playlists,
    FileBrowser,
    BrowserPath,
    UrlInput,
    DspGen,
}

enum NumEditTarget {
    None,
    ParamFreq,
    ParamQ,
    ParamGain,
    EqPreamp,
    GraphicGain,
}

enum MouseDragTarget {
    None,
    TimelineSeek,
    EqDivider,
    EqPlot,
    EqFader,
    FooterVol,
    QueueDivider,
    QueueRightDivider,
}

// Standalone flat queue entry and 128-slot cache (kept outside `TuiModel` to avoid bloating it by ~50 KB).
struct TuiQueueEntry {
    title:       u8[128] = [0; 128],
    title_len:   u8      = 0,
    uri:         u8[256] = [0; 256],
    uri_len:     u16     = 0,
    duration_ms: u64     = 0,
    is_stream:   bool    = false,
}

struct TuiFullQueueCache {
    rev:    u64                = 0,
    cursor: i64                = -1,
    total:  i64                = 0,
    count:  i64                = 0,
    items:  TuiQueueEntry[128] = [TuiQueueEntry { .. }; 128],
}

struct TuiModel {
    screen:              TuiScreen                       = TuiScreen.EqAnalysis,
    eq_focus:            EqSubFocus                      = EqSubFocus.BandEdit,
    q_focus:             QueueSubFocus                   = QueueSubFocus.QueueList,
    show_presets:        bool                            = false,
    show_apo_drawer:     bool                            = false,
    selected_band:       i64                             = 0,
    fader_scroll:        i64                             = 0,
    selected_gen:        i64                             = 0,
    show_phase:          bool                            = false,
    zen_cassette:        bool                            = false,
    show_help:           bool                            = false,
    show_welcome:        bool                            = false,
    vu_analog:           bool                            = false,
    show_spec_eq:        bool                            = false,
    reel_phase:          f64                             = 0.0,
    clip_hold_l:         u8                              = 0,
    clip_hold_r:         u8                              = 0,
    lim_hold:            u8                              = 0,
    last_area_w:         i32                             = 80,
    last_area_h:         i32                             = 24,
    eq_plot_rect:        loon::Rect                      = loon::Rect { .. },
    eq_mode_rect:        loon::Rect                      = loon::Rect { .. },
    eq_preamp_rect:      loon::Rect                      = loon::Rect { .. },
    eq_body_rect:        loon::Rect                      = loon::Rect { .. },
    eq_preset_bar_rect:  loon::Rect                      = loon::Rect { .. },
    eq_view_rect:        loon::Rect                      = loon::Rect { .. },
    eq_div_rect:         loon::Rect                      = loon::Rect { .. },
    eq_split_pct:        i64                             = 48,
    eq_top_rows:         i32                             = 0,
    eq_drag_start_y:     i32                             = 0,
    eq_drag_start_h:     i32                             = 0,
    eq_fader_y0:         i32                             = 0,
    eq_fader_h:          i32                             = 0,
    eq_fader_span:       f64                             = 12.0,
    seek_rect:           loon::Rect                      = loon::Rect { .. },
    tab_rects:           loon::Rect[3]                   = [loon::Rect { .. }; 3],
    tape_btn_rect:       loon::Rect                      = loon::Rect { .. },
    help_btn_rect:       loon::Rect                      = loon::Rect { .. },
    vol_rect:            loon::Rect                      = loon::Rect { .. },
    rate_rect:           loon::Rect                      = loon::Rect { .. },
    eq_footer_rect:      loon::Rect                      = loon::Rect { .. },
    mouse_drag:          MouseDragTarget                 = MouseDragTarget.None,
    meter_mode_rect:     loon::Rect                      = loon::Rect { .. },
    zen_btns_rect:       loon::Rect                      = loon::Rect { .. },
    q_list_rect:         loon::Rect                      = loon::Rect { .. },
    q_view_rect:         loon::Rect                      = loon::Rect { .. },
    q_div_rect:          loon::Rect                      = loon::Rect { .. },
    q_right_rect:        loon::Rect                      = loon::Rect { .. },
    q_rdiv_rect:         loon::Rect                      = loon::Rect { .. },
    q_pl_rect:           loon::Rect                      = loon::Rect { .. },
    q_pl_list_rect:      loon::Rect                      = loon::Rect { .. },
    q_pl_new_rect:       loon::Rect                      = loon::Rect { .. },
    q_pl_save_rect:      loon::Rect                      = loon::Rect { .. },
    q_pl_del_rect:       loon::Rect                      = loon::Rect { .. },
    q_rep_rect:          loon::Rect                      = loon::Rect { .. },
    q_shuf_rect:         loon::Rect                      = loon::Rect { .. },
    q_dsp_btn_rect:      loon::Rect                      = loon::Rect { .. },
    q_browser_rect:      loon::Rect                      = loon::Rect { .. },
    q_path_rect:         loon::Rect                      = loon::Rect { .. },
    q_drives_btn_rect:   loon::Rect                      = loon::Rect { .. },
    q_music_btn_rect:    loon::Rect                      = loon::Rect { .. },
    q_home_btn_rect:     loon::Rect                      = loon::Rect { .. },
    q_all_btn_rect:      loon::Rect                      = loon::Rect { .. },
    q_dsp_modal_rect:    loon::Rect                      = loon::Rect { .. },
    q_dsp_close_rect:    loon::Rect                      = loon::Rect { .. },
    q_dsp_ctrl_rects:    loon::Rect[12]                  = [loon::Rect { .. }; 12],
    picker_rect:         loon::Rect                      = loon::Rect { .. },
    url_rect:            loon::Rect                      = loon::Rect { .. },
    dsp_rect:            loon::Rect                      = loon::Rect { .. },
    q_scroll:            i64                             = 0,
    browser_scroll:      i64                             = 0,
    pl_sel:              i64                             = 0,
    q_split_pct:         i32                             = 54,
    q_right_split_pct:   i32                             = 42,
    q_drag_start_x:      i32                             = 0,
    q_drag_start_y:      i32                             = 0,
    q_drag_start_pct:    i32                             = 0,
    show_dsp_modal:      bool                            = false,
    browser_filter_all:  bool                            = false,
    browser_path_edit:   bool                            = false,
    browser_path_len:    u16                             = 0,
    browser_path_buf:    u8[256]                         = [0; 256],
    browser_dir:         u8[256]                         = [0; 256],
    browser_dir_len:     u16                             = 0,
    pl_creating:         bool                            = false,
    pl_input:            u8[48]                          = [0; 48],
    pl_input_len:        u8                              = 0,
    sel_marquee_gen:     u64                             = 0,
    browser_marquee_gen: u64                             = 0,
    num_edit:            NumEditTarget                   = NumEditTarget.None,
    num_band:            i64                             = 0,
    num_pristine:        bool                            = false,
    num_rect:            loon::Rect                      = loon::Rect { .. },
    last_click_tick:     u64                             = 0,
    last_click_x:        i32                             = -1,
    last_click_y:        i32                             = -1,
    eq_y_span:           f64                             = 12.0,
    gonio_hist_x:        i8[256]                         = [0; 256],
    gonio_hist_y:        i8[256]                         = [0; 256],
    gonio_hist_len:      u8[8]                           = [0; 8],
    gonio_hist_head:     i64                             = 0,
    lufs_hist:           i16[128]                        = [-1200; 128],
    corr_hist:           i8[128]                         = [0; 128],
    wf_min:              i8[128]                         = [0; 128],
    wf_max:              i8[128]                         = [0; 128],
    wf_band_rgb:         u32[128]                        = [0; 128],
    vis_hist_head:       i64                             = 0,
    vis_hist_len:        i64                             = 0,
    active_theme:        i64                             = 0,
    show_vis_picker:     bool                            = false,
    vis_picker_tab:      u8                              = 0,
    vis_picker_sel:      i64                             = 0,
    vis_picker_rect:     loon::Rect                      = loon::Rect { .. },
    eq_table:            loon::TableState                = loon::TableState { row: 0, column: 0, offset: 0 },
    q_table:             loon::TableState                = loon::TableState { row: 0, column: 0, offset: 0 },
    preset_list:         loon::ListState                 = loon::ListState { selected: 0, offset: 0 },
    port:                u16                             = 0,
    connected:           bool                            = false,
    offline_mode:        bool                            = false,
    rec_cmds:            kometa_ipc::DaemonCmd[16]       = [kometa_ipc::DaemonCmd { .. }; 16],
    rec_count:           i64                             = 0,
    snap:                kometa_ipc::DaemonStateSnapshot = kometa_ipc::DaemonStateSnapshot { .. },
    vis:                 kometa_ipc::DaemonVisPacket     = kometa_ipc::DaemonVisPacket { .. },
    presets:             kometa_ipc::DaemonPresetList    = kometa_ipc::DaemonPresetList { .. },
    playlists:           kometa_ipc::DaemonPlaylistList  = kometa_ipc::DaemonPlaylistList { .. },
    local_eq:            kometa_dsp::EqualizerRack       = kometa_dsp::EqualizerRack { .. },
    log_freqs:           f32[128]                        = [0.0; 128],
    mag_db:              f32[128]                        = [0.0; 128],
    phase_rad:           f32[128]                        = [0.0; 128],
    peak_gain_db:        f64                             = 0.0,
    status_msg:          u8[128]                         = [0; 128],
    status_len:          u8                              = 0,
    status_ttl:          u8                              = 0,
    tick_count:          u64                             = 0,
    vis_tick:            u64                             = 0,
    ui_tick:             u64                             = 0,
    title_marquee_gen:   u64                             = 0,
    vis_layout:          VisLayoutState                  = VisLayoutState { .. },
    vis_cfg_path:        u8[256]                         = [0; 256],
    vis_cfg_len:         u16                             = 0,
}

fn tui_u8_to_eq_mode(v: u8) -> kometa_dsp::EqMode {
    if v == 1 { return kometa_dsp::EqMode.Graphic10; }
    if v == 2 { return kometa_dsp::EqMode.Graphic15; }
    if v == 3 { return kometa_dsp::EqMode.Graphic31; }
    return kometa_dsp::EqMode.Parametric;
}

fn tui_u8_to_biquad(v: u8) -> kometa_dsp::BiquadKind {
    if v == 0 { return kometa_dsp::BiquadKind.Lowpass; }
    if v == 1 { return kometa_dsp::BiquadKind.Highpass; }
    if v == 2 { return kometa_dsp::BiquadKind.Bandpass; }
    if v == 3 { return kometa_dsp::BiquadKind.LowShelf; }
    if v == 4 { return kometa_dsp::BiquadKind.HighShelf; }
    if v == 6 { return kometa_dsp::BiquadKind.Notch; }
    if v == 7 { return kometa_dsp::BiquadKind.Allpass; }
    return kometa_dsp::BiquadKind.Peaking;
}

fn tui_biquad_to_u8(k: kometa_dsp::BiquadKind) -> u8 {
    return match k {
        Lowpass => 0, Highpass => 1, Bandpass => 2, LowShelf => 3,
        HighShelf => 4, Peaking => 5, Notch => 6, Allpass => 7,
    };
}

fn model_recompute_curve(m: TuiModel&) {
    m.peak_gain_db = m.local_eq.eval_response(m.log_freqs[..], m.mag_db[..], m.phase_rad[..]);
}

// Initializes `m` with a 128-point log frequency axis [20 Hz .. 20 kHz] and flat 48 kHz EQ rack.
fn model_init(m: TuiModel&) {
    m = TuiModel { .. };
    for i in TUI_EQ_CURVE_POINTS {
        let t = i / ((TUI_EQ_CURVE_POINTS - 1) as f64);
        m.log_freqs[i] = (20.0 * kometa_dsp::dsp_pow10(t * 3.0)) as f32;
    }
    m.local_eq.init(48000);
    vis_layout_init(m.vis_layout);
    model_recompute_curve(m);
}

fn model_set_status(m: TuiModel&, msg: const u8[:]) {
    kometa_ipc::ipc_set_text8(m.status_msg, m.status_len, msg);
    m.status_ttl = if m.status_len > 0 { 120 } else { 0 };
}

fn model_record_cmd(m: TuiModel&, cmd: const kometa_ipc::DaemonCmd&) {
    let idx = m.rec_count % 16;
    m.rec_cmds[idx] = cmd;
    m.rec_count += 1;
}

fn model_push_gonio(m: TuiModel&, v: const kometa_ipc::DaemonVisPacket&) {
    let slot = m.gonio_hist_head % TUI_GONIO_TRAIL_FRAMES;
    let base = slot * TUI_GONIO_FRAME_PTS;
    let gn = clamp(v.gonio_len as i64, 0, TUI_GONIO_FRAME_PTS);
    for i in gn {
        m.gonio_hist_x[base + i] = v.gonio_x[i];
        m.gonio_hist_y[base + i] = v.gonio_y[i];
    }
    m.gonio_hist_len[slot] = gn as! u8;
    m.gonio_hist_head += 1;
}

fn model_clear_gonio(m: TuiModel&) {
    for i in TUI_GONIO_TRAIL_FRAMES { m.gonio_hist_len[i] = 0; }
    m.gonio_hist_head = 0;
}

fn model_clear_vis_hist(m: TuiModel&) {
    for i in 128 {
        m.lufs_hist[i] = -1200;
        m.corr_hist[i] = 0;
        m.wf_min[i] = 0;
        m.wf_max[i] = 0;
        m.wf_band_rgb[i] = 0;
    }
    m.vis_hist_head = 0;
    m.vis_hist_len = 0;
}

// Pushes one `VIS2` snapshot into the 128-slot client history rings (LUFS, correlation, waveform).
fn model_push_vis_hist(m: TuiModel&, v: const kometa_ipc::DaemonVisPacket&) {
    let slot = m.vis_hist_head % 128;
    let lufs_c = if kometa_dsp::dsp_is_finite_f32(v.lufs_s_db) {
        let lufs_f = clamp(v.lufs_s_db as f64, -120.0, 20.0);
        (lufs_f * 10.0) as! i64
    } else {
        -1200
    };
    let corr_c = if kometa_dsp::dsp_is_finite_f32(v.correlation) {
        let corr_f = clamp(v.correlation as f64, -1.0, 1.0);
        (corr_f * 100.0) as! i64
    } else {
        0
    };
    m.lufs_hist[slot] = clamp(lufs_c, -1200, 200) as! i16;
    m.corr_hist[slot] = clamp(corr_c, -100, 100) as! i8;

    let sn = clamp(v.scope_len as i64, 0, 64);
    var lo: i8 = 0;
    var hi: i8 = 0;
    if sn > 0 {
        lo = 127;
        hi = -128;
        for i in sn {
            let s = v.scope_q[i];
            if s < lo { lo = s; }
            if s > hi { hi = s; }
        }
    }
    m.wf_min[slot] = lo;
    m.wf_max[slot] = hi;
    let r = v.bass_energy as u32;
    let g = v.mid_energy as u32;
    let b = v.high_energy as u32;
    m.wf_band_rgb[slot] = (r << 16) | (g << 8) | b;

    m.vis_hist_head += 1;
    if m.vis_hist_len < 128 { m.vis_hist_len += 1; }
}

fn model_sync_vis(m: TuiModel&, v: const kometa_ipc::DaemonVisPacket&) {
    m.vis = v;
    model_push_gonio(m, v);
    model_push_vis_hist(m, v);
    if v.clip_l { m.clip_hold_l = 18; }
    if v.clip_r { m.clip_hold_r = 18; }
    if v.lim_active { m.lim_hold = 18; }
}

// Synchronizes `m.snap` and rebuilds `m.local_eq` + 128-point composite magnitude/phase curve.
fn model_sync_snapshot(m: TuiModel&, s: const kometa_ipc::DaemonStateSnapshot&) {
    if !s.playing && m.vis.playing {
        m.vis = kometa_ipc::DaemonVisPacket { .. };
        model_clear_gonio(m);
        model_clear_vis_hist(m);
        m.clip_hold_l = 0;
        m.clip_hold_r = 0;
        m.lim_hold = 0;
    }
    let old_uri = kometa_ipc::ipc_text(m.snap.uri, m.snap.uri_len);
    let new_uri = kometa_ipc::ipc_text(s.uri, s.uri_len);
    if tui_track_display_name(m.snap) != tui_track_display_name(s) || old_uri != new_uri {
        m.title_marquee_gen = m.ui_tick;
    }
    m.snap = s;
    let sr = if s.sample_rate >= 8000 { s.sample_rate } else { 48000 };
    m.local_eq.sample_rate = sr;
    m.local_eq.set_mode(tui_u8_to_eq_mode(s.eq_mode));
    m.local_eq.set_bypass(s.eq_bypass);
    m.local_eq.set_preamp(s.eq_preamp_db);

    let bc = clamp(s.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    m.local_eq.band_count = bc;
    for i in bc {
        let b = s.eq_bands[i];
        let ch = if b.channel == 1 {
            kometa_dsp::EqChannel.Left
        } else if b.channel == 2 {
            kometa_dsp::EqChannel.Right
        } else {
            kometa_dsp::EqChannel.All
        };
        let _ = m.local_eq.set_band(i, kometa_dsp::EqBand {
            enabled: b.enabled,
            channel: ch,
            kind:    tui_u8_to_biquad(b.kind),
            freq_hz: b.freq_hz,
            q:       b.q,
            gain_db: b.gain_db,
        });
    }
    model_recompute_curve(m);

    if bc > 0 {
        m.selected_band = clamp(m.selected_band, 0, bc - 1);
    } else {
        m.selected_band = 0;
    }
    m.eq_table.row = m.selected_band;
    let max_q_items = max(s.queue_count, s.queue_window_len);
    if max_q_items > 0 {
        m.q_table.row = clamp(m.q_table.row, 0, max_q_items - 1);
    } else {
        m.q_table.row = 0;
    }
}

fn tui_strip_dir(raw: const u8[:]) -> const u8[:] {
    guard find(raw, "://") < 0 else { return raw; }
    var last_sep: i64 = -1;
    for i in raw.len {
        let ch = raw[i];
        if ch == '/' || ch == '\\' { last_sep = i; }
    }
    if last_sep >= 0 && last_sep + 1 < raw.len {
        return raw[(last_sep + 1)..];
    }
    return raw;
}

// Extracts a clean display track name from `s`, stripping local filesystem folder prefixes.
fn tui_track_display_name(s: const kometa_ipc::DaemonStateSnapshot&) -> const u8[:] {
    if s.icy_title_len > 0 { return kometa_ipc::ipc_text(s.icy_title, s.icy_title_len); }
    if s.title_len > 0 { return tui_strip_dir(kometa_ipc::ipc_text(s.title, s.title_len)); }
    if s.uri_len > 0 { return tui_strip_dir(kometa_ipc::ipc_text(s.uri, s.uri_len)); }
    if s.gen_active { return "Signal Generator"; }
    return "No cassette inserted";
}

// Updates `m.playlists` from a daemon playlist list snapshot and clamps `m.pl_sel`.
fn model_sync_playlists(m: TuiModel&, list: const kometa_ipc::DaemonPlaylistList&) {
    m.playlists = list;
    if list.count > 0 {
        m.pl_sel = clamp(m.pl_sel, 0, list.count - 1);
    } else {
        m.pl_sel = 0;
    }
}

// Copies persisted Screen-3 splitter ratios and browser directory from `m.vis_layout` into `m`.
fn model_sync_prefs_from_layout(m: TuiModel&) {
    m.q_split_pct = clamp(m.vis_layout.q_split_pct, VIS_Q_SPLIT_MIN, VIS_Q_SPLIT_MAX);
    m.q_right_split_pct = clamp(m.vis_layout.q_right_split_pct, VIS_Q_RIGHT_SPLIT_MIN, VIS_Q_RIGHT_SPLIT_MAX);
    kometa_ipc::ipc_set_text16(
        m.browser_dir,
        m.browser_dir_len,
        kometa_ipc::ipc_text(m.vis_layout.last_browser_dir, m.vis_layout.last_browser_dir_len),
    );
}

// Mirrors Screen-3 splitter ratios and browser directory into `m.vis_layout` and marks it dirty.
fn model_save_prefs_to_layout(m: TuiModel&) {
    m.vis_layout.q_split_pct = clamp(m.q_split_pct, VIS_Q_SPLIT_MIN, VIS_Q_SPLIT_MAX);
    m.vis_layout.q_right_split_pct = clamp(m.q_right_split_pct, VIS_Q_RIGHT_SPLIT_MIN, VIS_Q_RIGHT_SPLIT_MAX);
    kometa_ipc::ipc_set_text16(
        m.vis_layout.last_browser_dir,
        m.vis_layout.last_browser_dir_len,
        kometa_ipc::ipc_text(m.browser_dir, m.browser_dir_len),
    );
    m.vis_layout.dirty_save = true;
}

fn model_read_queue_entry_json(r: json::Reader&, scratch: u8[>..]&) -> TuiQueueEntry {
    var ent = TuiQueueEntry { .. };
    json::each_member(r) { key =>
        if key == "uri" {
            kometa_ipc::ipc_set_text16(ent.uri, ent.uri_len, json::read_string(r, scratch));
        } else if key == "label" || key == "title" {
            kometa_ipc::ipc_set_text8(ent.title, ent.title_len, json::read_string(r, scratch));
        } else if key == "duration_ms" {
            ent.duration_ms = max(0, json::read_int(r)) as! u64;
        } else if key == "is_stream" {
            ent.is_stream = json::read_bool(r);
        } else {
            json::skip(r);
        }
    };
    return ent;
}

// Parses `/api/v1/queue` JSON payload directly into `out` without an intermediate 50 KB array.
//
// Example:
//     var cache = TuiFullQueueCache { .. };
//     assert(model_decode_queue_json("{\"rev\":2,\"cursor\":0,\"total\":1,\"items\":[{\"uri\":\"a.mp3\",\"label\":\"A\",\"duration_ms\":1000,\"is_stream\":false}]}", cache));
fn model_decode_queue_json(raw: const u8[:], out: TuiFullQueueCache&) -> bool {
    out.rev = 0;
    out.cursor = -1;
    out.total = 0;
    out.count = 0;
    var committed = false;
    defer if !committed {
        out.rev = 0;
        out.cursor = -1;
        out.total = 0;
        out.count = 0;
    }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "rev" {
            out.rev = max(0, json::read_int(r)) as! u64;
        } else if key == "cursor" {
            out.cursor = json::read_int(r);
        } else if key == "total" {
            out.total = max(0, json::read_int(r));
        } else if key == "items" {
            json::each_element(r) {
                let ent = model_read_queue_entry_json(r, scratch);
                if out.count < 128 {
                    out.items[out.count] = ent;
                    out.count += 1;
                }
            };
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) else { return false; }
    if out.total < out.count { out.total = out.count; }
    committed = true;
    return true;
}

// Decodes a `DaemonQueueText` sidecar message into `out`, preserving `pkt.rev` if positive.
fn model_sync_queue_text(out: TuiFullQueueCache&, pkt: const kometa_ipc::DaemonQueueText&) -> bool {
    let raw = kometa_ipc::ipc_text(pkt.data, pkt.len);
    guard model_decode_queue_json(raw, out) else { return false; }
    if pkt.rev > 0 && out.rev == 0 { out.rev = pkt.rev; }
    return true;
}
