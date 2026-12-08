// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose reactive UI state model and local EQ frequency-response cache for `kometa-tui`.
// Note: No nested `root struct` fields and no module-level non-flat globals here so
// `tui/client.goose`'s `thread_fn` stays cleanly isolated.
namespace kometa_tui;

import std;
import loon from "../vendor/loon";
import kometa_dsp from "..";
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
    FileBrowser,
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

struct TuiModel {
    screen:             TuiScreen                       = TuiScreen.EqAnalysis,
    eq_focus:           EqSubFocus                      = EqSubFocus.BandEdit,
    q_focus:            QueueSubFocus                   = QueueSubFocus.QueueList,
    show_presets:       bool                            = false,
    show_apo_drawer:    bool                            = false,
    selected_band:      i64                             = 0,
    fader_scroll:       i64                             = 0,
    selected_gen:       i64                             = 0,
    show_phase:         bool                            = false,
    zen_cassette:       bool                            = false,
    show_help:          bool                            = false,
    show_welcome:       bool                            = false,
    vu_analog:          bool                            = false,
    show_spec_eq:       bool                            = false,
    reel_phase:         f64                             = 0.0,
    clip_hold_l:        u8                              = 0,
    clip_hold_r:        u8                              = 0,
    lim_hold:           u8                              = 0,
    last_area_w:        i32                             = 80,
    last_area_h:        i32                             = 24,
    eq_plot_rect:       loon::Rect                      = loon::Rect { .. },
    eq_mode_rect:       loon::Rect                      = loon::Rect { .. },
    eq_preamp_rect:     loon::Rect                      = loon::Rect { .. },
    eq_body_rect:       loon::Rect                      = loon::Rect { .. },
    eq_preset_bar_rect: loon::Rect                      = loon::Rect { .. },
    meter_mode_rect:    loon::Rect                      = loon::Rect { .. },
    zen_btns_rect:      loon::Rect                      = loon::Rect { .. },
    q_list_rect:        loon::Rect                      = loon::Rect { .. },
    picker_rect:        loon::Rect                      = loon::Rect { .. },
    url_rect:           loon::Rect                      = loon::Rect { .. },
    dsp_rect:           loon::Rect                      = loon::Rect { .. },
    num_edit:           NumEditTarget                   = NumEditTarget.None,
    num_band:           i64                             = 0,
    num_pristine:       bool                            = false,
    num_rect:           loon::Rect                      = loon::Rect { .. },
    last_click_tick:    u64                             = 0,
    last_click_x:       i32                             = -1,
    last_click_y:       i32                             = -1,
    eq_y_span:          f64                             = 12.0,
    gonio_hist_x:       i8[256]                         = [0; 256],
    gonio_hist_y:       i8[256]                         = [0; 256],
    gonio_hist_len:     u8[8]                           = [0; 8],
    gonio_hist_head:    i64                             = 0,
    lufs_hist:          i16[128]                        = [-1200; 128],
    corr_hist:          i8[128]                         = [0; 128],
    wf_min:             i8[128]                         = [0; 128],
    wf_max:             i8[128]                         = [0; 128],
    wf_band_rgb:        u32[128]                        = [0; 128],
    vis_hist_head:      i64                             = 0,
    vis_hist_len:       i64                             = 0,
    active_theme:       i64                             = 0,
    show_vis_picker:    bool                            = false,
    vis_picker_tab:     u8                              = 0,
    vis_picker_sel:     i64                             = 0,
    vis_picker_rect:    loon::Rect                      = loon::Rect { .. },
    eq_table:           loon::TableState                = loon::TableState { row: 0, column: 0, offset: 0 },
    q_table:            loon::TableState                = loon::TableState { row: 0, column: 0, offset: 0 },
    preset_list:        loon::ListState                 = loon::ListState { selected: 0, offset: 0 },
    port:               u16                             = 0,
    connected:          bool                            = false,
    offline_mode:       bool                            = false,
    rec_cmds:           kometa_ipc::DaemonCmd[16]       = [kometa_ipc::DaemonCmd { .. }; 16],
    rec_count:          i64                             = 0,
    snap:               kometa_ipc::DaemonStateSnapshot = kometa_ipc::DaemonStateSnapshot { .. },
    vis:                kometa_ipc::DaemonVisPacket     = kometa_ipc::DaemonVisPacket { .. },
    presets:            kometa_ipc::DaemonPresetList    = kometa_ipc::DaemonPresetList { .. },
    local_eq:           kometa_dsp::EqualizerRack       = kometa_dsp::EqualizerRack { .. },
    log_freqs:          f32[128]                        = [0.0; 128],
    mag_db:             f32[128]                        = [0.0; 128],
    phase_rad:          f32[128]                        = [0.0; 128],
    peak_gain_db:       f64                             = 0.0,
    status_msg:         u8[128]                         = [0; 128],
    status_len:         u8                              = 0,
    status_ttl:         u8                              = 0,
    tick_count:         u64                             = 0,
    vis_layout:         VisLayoutState                  = VisLayoutState { .. },
    vis_cfg_path:       u8[256]                         = [0; 256],
    vis_cfg_len:        u16                             = 0,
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
    if s.queue_window_len > 0 {
        m.q_table.row = clamp(m.q_table.row, 0, s.queue_window_len - 1);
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
