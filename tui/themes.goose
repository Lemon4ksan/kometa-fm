// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Two-layer theme engine (ChromeTheme + VisPalette), 9 built-in themes,
// and custom `<data_dir>/themes/*.json` loader via `std::json` and `loon::parse_color`.
namespace kometa_tui;

import std;
import json;
import loon from "nicodes/loon@v0.7.1";
import kometa_ipc from "../ipc";

const TUI_THEME_CAP: i64 = 32;

enum VisColorMode {
    Amplitude,
    Frequency,
    StereoPhase,
    TrailAge,
    Mono,
}

struct ChromeTheme {
    bg_deck:              u32  = 0x0E111A,
    bg_surface:           u32  = 0x161B28,
    fg_text:              u32  = 0xEAE6DF,
    fg_dim:               u32  = 0x64748B,
    border_idle:          u32  = 0x64748B,
    border_active:        u32  = 0xFDE68A,
    accent:               u32  = 0x22D3EE,
    ok:                   u32  = 0xA3E635,
    warn:                 u32  = 0xFDE68A,
    clip_fg:              u32  = 0xFFFFFF,
    clip_bg:              u32  = 0xE11D48,
    use_terminal_palette: bool = false,
}

struct VisPalette {
    name:       u8[32]       = [0; 32],
    name_len:   u8           = 0,
    stops_pos:  f32[6]       = [0.0; 6],
    stops_rgb:  u32[6]       = [0; 6],
    stop_count: u8           = 0,
    peak_rgb:   u32          = 0xFDE68A,
    trail_rgb:  u32          = 0x3B82F6,
    color_mode: VisColorMode = VisColorMode.Amplitude,
}

struct TuiThemeEntry {
    name:     u8[32]      = [0; 32],
    name_len: u8          = 0,
    chrome:   ChromeTheme = ChromeTheme { .. },
    palette:  VisPalette  = VisPalette { .. },
}

struct TuiThemeRegistry {
    entries: TuiThemeEntry[32] = [TuiThemeEntry { .. }; 32],
    count:   i64               = 0,
}

struct TuiThemeStyles {
    deck:           loon::Style = loon::Style { .. },
    surface:        loon::Style = loon::Style { .. },
    dim:            loon::Style = loon::Style { .. },
    border_idle:    loon::Style = loon::Style { .. },
    border_active:  loon::Style = loon::Style { .. },
    accent:         loon::Style = loon::Style { .. },
    ok:             loon::Style = loon::Style { .. },
    warn:           loon::Style = loon::Style { .. },
    clip:           loon::Style = loon::Style { .. },
    magenta:        loon::Style = loon::Style { .. },
    surface_accent: loon::Style = loon::Style { .. },
    surface_warn:   loon::Style = loon::Style { .. },
    surface_dim:    loon::Style = loon::Style { .. },
    surface_ok:     loon::Style = loon::Style { .. },
    badge_play:     loon::Style = loon::Style { .. },
    badge_pause:    loon::Style = loon::Style { .. },
    badge_xfade:    loon::Style = loon::Style { .. },
    sel_row:        loon::Style = loon::Style { .. },
    highlight_fg:   loon::Color = loon::Color.Default,
}

var g_theme_reg: TuiThemeRegistry = TuiThemeRegistry { .. };
var g_ui_theme:  TuiThemeEntry    = TuiThemeEntry { .. };
var g_ui_styles: TuiThemeStyles   = TuiThemeStyles { .. };
var g_ui_ready:  bool             = false;

fn tui_lerp_pixel(c0: u32, c1: u32, t: f64) -> loon::Pixel {
    let u = if t != t { 0.0 } else { clamp(t, 0.0, 1.0) };
    let r0 = ((c0 >> 16) & 255) as f64;
    let g0 = ((c0 >> 8) & 255) as f64;
    let b0 = (c0 & 255) as f64;
    let r1 = ((c1 >> 16) & 255) as f64;
    let g1 = ((c1 >> 8) & 255) as f64;
    let b1 = (c1 & 255) as f64;
    let r = (r0 + (r1 - r0) * u + 0.5) as! u8;
    let g = (g0 + (g1 - g0) * u + 0.5) as! u8;
    let b = (b0 + (b1 - b0) * u + 0.5) as! u8;
    return loon::Pixel { r, g, b, 255 };
}

fn tui_theme_name(e: const TuiThemeEntry&) -> const u8[:] {
    return kometa_ipc::ipc_text(e.name[..], e.name_len);
}

fn tui_theme_surface_bg(chrome: const ChromeTheme&) -> loon::Pixel {
    if chrome.use_terminal_palette { return loon::Pixel { .. }; }
    return loon::pixel(chrome.bg_deck);
}

fn tui_theme_sample(pal: const VisPalette&, norm_0_1: f64, mode: VisColorMode) -> loon::Pixel {
    let t = if norm_0_1 != norm_0_1 { 0.0 } else { clamp(norm_0_1, 0.0, 1.0) };
    let n = clamp(pal.stop_count as i64, 0, 6);
    if mode == VisColorMode.Mono {
        let base_rgb = if n > 0 { pal.stops_rgb[n - 1] } else { pal.peak_rgb };
        return tui_lerp_pixel(0x000000, base_rgb, 0.20 + 0.80 * t);
    }
    if mode == VisColorMode.TrailAge {
        let dim_trail = ((((pal.trail_rgb >> 16) & 255) * 3 / 10) << 16)
            | ((((pal.trail_rgb >> 8) & 255) * 3 / 10) << 8)
            | ((pal.trail_rgb & 255) * 3 / 10);
        if t <= 0.5 { return tui_lerp_pixel(dim_trail, pal.trail_rgb, t * 2.0); }
        return tui_lerp_pixel(pal.trail_rgb, pal.peak_rgb, (t - 0.5) * 2.0);
    }
    if mode == VisColorMode.StereoPhase {
        let cool_sum = (pal.trail_rgb & 255) + ((pal.trail_rgb >> 8) & 255);
        let cool_r = (pal.trail_rgb >> 16) & 255;
        let cool_rgb = if pal.trail_rgb != 0 && cool_sum > cool_r { pal.trail_rgb } else { 0x22D3EE };
        if t <= 0.5 { return tui_lerp_pixel(0xF43F5E, pal.peak_rgb, t * 2.0); }
        return tui_lerp_pixel(pal.peak_rgb, cool_rgb, (t - 0.5) * 2.0);
    }
    if n == 0 { return loon::pixel(pal.peak_rgb); }
    if n == 1 { return loon::pixel(pal.stops_rgb[0]); }
    if t <= pal.stops_pos[0] { return loon::pixel(pal.stops_rgb[0]); }
    for i in (n - 1) {
        let p0: f64 = pal.stops_pos[i];
        let p1: f64 = pal.stops_pos[i + 1];
        if t <= p1 {
            let span = p1 - p0;
            let frac = if span > 1e-6 { (t - p0) / span } else { 0.0 };
            return tui_lerp_pixel(pal.stops_rgb[i], pal.stops_rgb[i + 1], frac);
        }
    }
    return loon::pixel(pal.stops_rgb[n - 1]);
}

fn tui_theme_sample_band(
    pal:       const VisPalette&,
    amp_norm:  f64,
    bin_idx:   i64,
    bin_count: i64,
    phase_0_1: f64 = -1.0,
    age_0_1:   f64 = -1.0,
) -> loon::Pixel {
    let norm = if pal.color_mode == VisColorMode.Frequency {
        (clamp(bin_idx, 0, max(0, bin_count - 1)) * 1.0) / max(1, bin_count - 1)
    } else if pal.color_mode == VisColorMode.StereoPhase {
        if phase_0_1 >= 0.0 { phase_0_1 } else { amp_norm }
    } else if pal.color_mode == VisColorMode.TrailAge {
        if age_0_1 >= 0.0 { age_0_1 } else { amp_norm }
    } else {
        amp_norm
    };
    return tui_theme_sample(pal, norm, pal.color_mode);
}

fn tui_contrast_ink(bg_hex: u32) -> loon::Color {
    let r = (bg_hex >> 16) & 255;
    let g = (bg_hex >> 8) & 255;
    let b = bg_hex & 255;
    let lum = (r * 299 + g * 587 + b * 114) / 1000;
    return if lum >= 128 { loon::rgb(0x0B1120) } else { loon::rgb(0xFFFFFF) };
}

fn tui_theme_chrome_styles(chrome: const ChromeTheme&) -> TuiThemeStyles {
    if chrome.use_terminal_palette {
        let def = loon::Color.Default;
        let c_dim = loon::Color.Indexed { index: 8 };
        let c_red = loon::Color.Indexed { index: 9 };
        let c_grn = loon::Color.Indexed { index: 10 };
        let c_yel = loon::Color.Indexed { index: 11 };
        let c_mag = loon::Color.Indexed { index: 13 };
        let c_cyn = loon::Color.Indexed { index: 14 };
        let c_wht = loon::Color.Indexed { index: 15 };
        let c_blk = loon::Color.Indexed { index: 0 };
        return TuiThemeStyles {
            deck:           loon::Style { fg: def, bg: def, .. },
            surface:        loon::Style { fg: def, bg: def, .. },
            dim:            loon::Style { fg: c_dim, bg: def, .. },
            border_idle:    loon::Style { fg: c_dim, bg: def, .. },
            border_active:  loon::Style { fg: c_yel, bg: def, bold: true, .. },
            accent:         loon::Style { fg: c_cyn, bg: def, bold: true, .. },
            ok:             loon::Style { fg: c_grn, bg: def, bold: true, .. },
            warn:           loon::Style { fg: c_yel, bg: def, bold: true, .. },
            clip:           loon::Style { fg: c_wht, bg: c_red, bold: true, .. },
            magenta:        loon::Style { fg: c_mag, bg: def, bold: true, .. },
            surface_accent: loon::Style { fg: c_cyn, bg: def, bold: true, .. },
            surface_warn:   loon::Style { fg: c_yel, bg: def, bold: true, .. },
            surface_dim:    loon::Style { fg: c_dim, bg: def, .. },
            surface_ok:     loon::Style { fg: c_grn, bg: def, bold: true, .. },
            badge_play:     loon::Style { fg: c_blk, bg: c_grn, bold: true, .. },
            badge_pause:    loon::Style { fg: c_blk, bg: c_yel, bold: true, .. },
            badge_xfade:    loon::Style { fg: c_blk, bg: c_mag, bold: true, .. },
            sel_row:        loon::Style { fg: c_blk, bg: c_cyn, bold: true, .. },
            highlight_fg:   c_cyn,
        };
    }
    let bg_d = loon::rgb(chrome.bg_deck);
    let bg_s = loon::rgb(chrome.bg_surface);
    let c_mag = loon::rgb(0xF472B6);
    return TuiThemeStyles {
        deck:           loon::Style { fg: loon::rgb(chrome.fg_text), bg: bg_d, .. },
        surface:        loon::Style { fg: loon::rgb(chrome.fg_text), bg: bg_s, .. },
        dim:            loon::Style { fg: loon::rgb(chrome.fg_dim), bg: bg_d, .. },
        border_idle:    loon::Style { fg: loon::rgb(chrome.border_idle), bg: bg_d, .. },
        border_active:  loon::Style { fg: loon::rgb(chrome.border_active), bg: bg_d, bold: true, .. },
        accent:         loon::Style { fg: loon::rgb(chrome.accent), bg: bg_d, bold: true, .. },
        ok:             loon::Style { fg: loon::rgb(chrome.ok), bg: bg_d, bold: true, .. },
        warn:           loon::Style { fg: loon::rgb(chrome.warn), bg: bg_d, bold: true, .. },
        clip:           loon::Style { fg: loon::rgb(chrome.clip_fg), bg: loon::rgb(chrome.clip_bg), bold: true, .. },
        magenta:        loon::Style { fg: c_mag, bg: bg_d, bold: true, .. },
        surface_accent: loon::Style { fg: loon::rgb(chrome.accent), bg: bg_s, bold: true, .. },
        surface_warn:   loon::Style { fg: loon::rgb(chrome.warn), bg: bg_s, bold: true, .. },
        surface_dim:    loon::Style { fg: loon::rgb(chrome.fg_dim), bg: bg_s, .. },
        surface_ok:     loon::Style { fg: loon::rgb(chrome.ok), bg: bg_s, bold: true, .. },
        badge_play:     loon::Style { fg: tui_contrast_ink(chrome.ok), bg: loon::rgb(chrome.ok), bold: true, .. },
        badge_pause:    loon::Style { fg: tui_contrast_ink(chrome.warn), bg: loon::rgb(chrome.warn), bold: true, .. },
        badge_xfade:    loon::Style { fg: loon::rgb(0x0B1120), bg: c_mag, bold: true, .. },
        sel_row:        loon::Style { fg: tui_contrast_ink(chrome.accent), bg: loon::rgb(chrome.accent), bold: true, .. },
        highlight_fg:   loon::rgb(chrome.accent),
    };
}

fn tui_make_palette(
    name:  const u8[:],
    pos:   const f32[:],
    rgb:   const u32[:],
    peak:  u32,
    trail: u32,
    mode:  VisColorMode,
) -> VisPalette {
    var p = VisPalette {
        peak_rgb:   peak,
        trail_rgb:  trail,
        color_mode: mode,
        ..
    };
    kometa_ipc::ipc_set_text8(p.name[..], p.name_len, name);
    let n = min(min(pos.len, rgb.len), 6);
    p.stop_count = n as! u8;
    for i in n {
        p.stops_pos[i] = pos[i];
        p.stops_rgb[i] = rgb[i];
    }
    return p;
}

fn tui_theme_add(reg: TuiThemeRegistry&, name: const u8[:], chrome: ChromeTheme, pal: VisPalette) {
    let existing = tui_theme_find(reg, name);
    var slot: i64 = existing;
    if slot < 0 {
        guard reg.count < TUI_THEME_CAP else { return; }
        slot = reg.count;
        reg.count += 1;
    }
    var e = TuiThemeEntry { chrome: chrome, palette: pal, .. };
    kometa_ipc::ipc_set_text8(e.name[..], e.name_len, name);
    reg.entries[slot] = e;
}

fn tui_theme_find(reg: const TuiThemeRegistry&, name: const u8[:]) -> i64 {
    let n = clamp(reg.count, 0, TUI_THEME_CAP);
    for i in n {
        if tui_theme_name(reg.entries[i]) == name { return i; }
    }
    return -1;
}

fn tui_theme_init_defaults(reg: TuiThemeRegistry&) {
    reg.count = 0;

    // 0: Kometa Default (Rave gradient + dark navy chrome)
    tui_theme_add(reg, "Kometa Default", ChromeTheme { .. },
        tui_make_palette("Rave", [0.0, 0.35, 0.72, 0.88, 1.0],
            [0x22D3EE, 0xA3E635, 0xFDE68A, 0xFB923C, 0xF472B6],
            0xFDE68A, 0x3B82F6, VisColorMode.Amplitude));

    // 1: Studio Reference (< -12 dB green, -12..-3 dB yellow, > -3 dB red)
    tui_theme_add(reg, "Studio Reference", ChromeTheme {
        bg_deck:     0x111318, bg_surface: 0x1B1F27, fg_text: 0xE5E7EB, fg_dim: 0x6B7280,
        border_idle: 0x4B5563, border_active: 0xF9FAFB, accent: 0x38BDF8,
        ok:          0x22C55E, warn: 0xFACC15, clip_fg: 0xFFFFFF, clip_bg: 0xDC2626, ..
    }, tui_make_palette("EBU Studio", [0.0, 0.799, 0.80, 0.949, 0.95, 1.0],
        [0x22C55E, 0x22C55E, 0xFACC15, 0xFACC15, 0xEF4444, 0xEF4444],
        0xFFFFFF, 0x15803D, VisColorMode.Amplitude));

    // 2: Magma
    tui_theme_add(reg, "Magma", ChromeTheme {
        bg_deck:     0x0B0712, bg_surface: 0x171026, fg_text: 0xFBF7F0, fg_dim: 0x7E6B98,
        border_idle: 0x5B3A82, border_active: 0xFBBF24, accent: 0xFB7185,
        ok:          0xF59E0B, warn: 0xFDE68A, clip_fg: 0x0B0712, clip_bg: 0xFEF08A, ..
    }, tui_make_palette("Magma", [0.0, 0.25, 0.55, 0.80, 1.0],
        [0x1E1148, 0x7C1D6F, 0xDC495A, 0xFB9B3A, 0xFCFDBF],
        0xFCFDBF, 0x7C1D6F, VisColorMode.Amplitude));

    // 3: CRT Amber
    tui_theme_add(reg, "CRT Amber", ChromeTheme {
        bg_deck:     0x0D0904, bg_surface: 0x1A1208, fg_text: 0xFCD34D, fg_dim: 0x92400E,
        border_idle: 0x78350F, border_active: 0xFDE68A, accent: 0xF59E0B,
        ok:          0xFBBF24, warn: 0xFDE68A, clip_fg: 0x0D0904, clip_bg: 0xFEF3C7, ..
    }, tui_make_palette("P3 Amber", [0.0, 0.45, 0.85, 1.0],
        [0x451A03, 0xD97706, 0xFBBF24, 0xFEF3C7],
        0xFEF3C7, 0x78350F, VisColorMode.Mono));

    // 4: CRT Green
    tui_theme_add(reg, "CRT Green", ChromeTheme {
        bg_deck:     0x040D07, bg_surface: 0x081A0E, fg_text: 0x86EFAC, fg_dim: 0x166534,
        border_idle: 0x14532D, border_active: 0xBBF7D0, accent: 0x4ADE80,
        ok:          0x22C55E, warn: 0xFEF08A, clip_fg: 0x040D07, clip_bg: 0xDCFCE7, ..
    }, tui_make_palette("P31 Green", [0.0, 0.45, 0.85, 1.0],
        [0x052E16, 0x16A34A, 0x4ADE80, 0xDCFCE7],
        0xDCFCE7, 0x166534, VisColorMode.Mono));

    // 5: Nord
    tui_theme_add(reg, "Nord", ChromeTheme {
        bg_deck:     0x2E3440, bg_surface: 0x3B4252, fg_text: 0xECEFF4, fg_dim: 0x81A1C1,
        border_idle: 0x4C566A, border_active: 0x88C0D0, accent: 0x88C0D0,
        ok:          0xA3BE8C, warn: 0xEBCB8B, clip_fg: 0xECEFF4, clip_bg: 0xBF616A, ..
    }, tui_make_palette("Polar Frost", [0.0, 0.35, 0.70, 0.90, 1.0],
        [0x5E81AC, 0x88C0D0, 0xA3BE8C, 0xEBCB8B, 0xBF616A],
        0xECEFF4, 0x5E81AC, VisColorMode.Amplitude));

    // 6: Gruvbox
    tui_theme_add(reg, "Gruvbox", ChromeTheme {
        bg_deck:     0x1D2021, bg_surface: 0x282828, fg_text: 0xEBDBB2, fg_dim: 0x928374,
        border_idle: 0x504945, border_active: 0xFABD2F, accent: 0x83A598,
        ok:          0xB8BB26, warn: 0xFABD2F, clip_fg: 0xFBF1C7, clip_bg: 0xCC241D, ..
    }, tui_make_palette("Gruvbox", [0.0, 0.35, 0.70, 0.90, 1.0],
        [0x458588, 0xB8BB26, 0xFABD2F, 0xFE8019, 0xFB4934],
        0xFBF1C7, 0x689D6A, VisColorMode.Amplitude));

    // 7: Tokyo Night
    tui_theme_add(reg, "Tokyo Night", ChromeTheme {
        bg_deck:     0x1A1B26, bg_surface: 0x24283B, fg_text: 0xC0CAF5, fg_dim: 0x565F89,
        border_idle: 0x414868, border_active: 0x7AA2F7, accent: 0x7DCFFF,
        ok:          0x9ECE6A, warn: 0xE0AF68, clip_fg: 0xFFFFFF, clip_bg: 0xF7768E, ..
    }, tui_make_palette("Tokyo", [0.0, 0.35, 0.70, 0.90, 1.0],
        [0x7AA2F7, 0x7DCFFF, 0x9ECE6A, 0xE0AF68, 0xF7768E],
        0xBB9AF7, 0x3D59A1, VisColorMode.Amplitude));

    // 8: Terminal Native (Color.Default + transparent Surface bg)
    tui_theme_add(reg, "Terminal Native", ChromeTheme {
        use_terminal_palette: true, ..
    }, tui_make_palette("ANSI Native", [0.0, 0.40, 0.75, 1.0],
        [0x00AAAA, 0x00CC44, 0xEEEE00, 0xEE3344],
        0xFFFFFF, 0x5577AA, VisColorMode.Amplitude));
}

fn tui_theme_ensure_init() {
    if g_theme_reg.count <= 0 {
        tui_theme_init_defaults(g_theme_reg);
    }
    if !g_ui_ready {
        g_ui_theme = g_theme_reg.entries[0];
        g_ui_styles = tui_theme_chrome_styles(g_ui_theme.chrome);
        g_ui_ready = true;
    }
}

fn tui_theme_get(idx: i64) -> TuiThemeEntry {
    tui_theme_ensure_init();
    let n = clamp(g_theme_reg.count, 1, TUI_THEME_CAP);
    let safe = ((idx % n) + n) % n;
    return g_theme_reg.entries[safe];
}

fn tui_theme_get_name(idx: i64) -> const u8[:] {
    tui_theme_ensure_init();
    let n = clamp(g_theme_reg.count, 1, TUI_THEME_CAP);
    let safe = ((idx % n) + n) % n;
    return tui_theme_name(g_theme_reg.entries[safe]);
}

fn tui_theme_sync_ui(m: const TuiModel&) {
    tui_theme_ensure_init();
    let n = clamp(g_theme_reg.count, 1, TUI_THEME_CAP);
    let idx = clamp(m.active_theme, 0, n - 1);
    g_ui_theme = g_theme_reg.entries[idx];
    g_ui_styles = tui_theme_chrome_styles(g_ui_theme.chrome);
    g_ui_ready = true;
}

fn tui_vis_node_palette(m: const TuiModel&, node: const VisSplitNode&) -> VisPalette {
    tui_theme_ensure_init();
    if node.palette_ovr >= 0 && node.palette_ovr < g_theme_reg.count {
        return g_theme_reg.entries[node.palette_ovr].palette;
    }
    return tui_theme_get(m.active_theme).palette;
}

fn tui_set_active_theme(m: TuiModel&, idx: i64) {
    tui_theme_ensure_init();
    let n = clamp(g_theme_reg.count, 1, TUI_THEME_CAP);
    let safe = ((idx % n) + n) % n;
    m.active_theme = safe;
    let nm = tui_theme_name(g_theme_reg.entries[safe]);
    kometa_ipc::ipc_set_text8(m.vis_layout.theme_name[..], m.vis_layout.theme_name_len, nm);
    m.vis_layout.dirty_save = true;
    tui_theme_sync_ui(m);
}

fn tui_sync_theme_from_layout(m: TuiModel&) {
    tui_theme_ensure_init();
    guard m.vis_layout.theme_name_len > 0 else { return; }
    let nm = kometa_ipc::ipc_text(m.vis_layout.theme_name[..], m.vis_layout.theme_name_len);
    let idx = tui_theme_find(g_theme_reg, nm);
    if idx >= 0 {
        m.active_theme = idx;
        tui_theme_sync_ui(m);
    }
}

fn tui_parse_rgb_hex(s: const u8[:]) -> u32, bool, bool {
    let col, ok = loon::parse_color(s);
    guard ok else { return 0, false, false; }
    match col {
        Default => { return 0, true, true; },
        Rgb c => {
            let v = ((c.red as u32) << 16) | ((c.green as u32) << 8) | c.blue;
            return v, true, false;
        },
        Indexed idx => {
            let ansi16: u32[16] = [
                0x000000, 0xAA0000, 0x00AA00, 0xAA5500, 0x0000AA, 0xAA00AA, 0x00AAAA, 0xAAAAAA,
                0x555555, 0xFF5555, 0x55FF55, 0xFFFF55, 0x5555FF, 0xFF55FF, 0x55FFFF, 0xFFFFFF,
            ];
            let i = idx.index as i64;
            return if i < 16 { ansi16[i] } else { 0xCCCCCC }, true, false;
        },
    }
}

fn tui_parse_color_mode(s: const u8[:]) -> VisColorMode {
    var low: u8[>..] = [];
    low.append(s);
    to_lower(low);
    if low == "frequency" || low == "freq" { return VisColorMode.Frequency; }
    if low == "stereophase" || low == "phase" || low == "stereo" { return VisColorMode.StereoPhase; }
    if low == "trailage" || low == "trail" { return VisColorMode.TrailAge; }
    if low == "mono" { return VisColorMode.Mono; }
    return VisColorMode.Amplitude;
}

fn tui_read_chrome_json(r: json::Reader&, c: ChromeTheme&, scratch: u8[>..]&) {
    json::each_member(r) { k =>
        if k == "use_terminal_palette" {
            c.use_terminal_palette = json::read_bool(r);
        } else if k == "bg_deck" || k == "bg_surface" || k == "fg_text" || k == "fg_dim"
            || k == "border_idle" || k == "border_active" || k == "accent"
            || k == "ok" || k == "warn" || k == "clip_fg" || k == "clip_bg"
        {
            let v = json::read_string(r, scratch);
            let rgb_v, ok, is_def = tui_parse_rgb_hex(v);
            if ok {
                if k == "bg_deck" {
                    if is_def { c.use_terminal_palette = true; } else { c.bg_deck = rgb_v; }
                } else if k == "bg_surface" { c.bg_surface = rgb_v; }
                else if k == "fg_text" { c.fg_text = rgb_v; }
                else if k == "fg_dim" { c.fg_dim = rgb_v; }
                else if k == "border_idle" { c.border_idle = rgb_v; }
                else if k == "border_active" { c.border_active = rgb_v; }
                else if k == "accent" { c.accent = rgb_v; }
                else if k == "ok" { c.ok = rgb_v; }
                else if k == "warn" { c.warn = rgb_v; }
                else if k == "clip_fg" { c.clip_fg = rgb_v; }
                else if k == "clip_bg" { c.clip_bg = rgb_v; }
            }
        } else { json::skip(r); }
    };
}

fn tui_read_palette_json(r: json::Reader&, p: VisPalette&, scratch: u8[>..]&) {
    json::each_member(r) { k =>
        if k == "name" {
            kometa_ipc::ipc_set_text8(p.name[..], p.name_len, json::read_string(r, scratch));
        } else if k == "color_mode" {
            p.color_mode = tui_parse_color_mode(json::read_string(r, scratch));
        } else if k == "peak" || k == "peak_rgb" {
            let rgb_v, ok, _ = tui_parse_rgb_hex(json::read_string(r, scratch));
            if ok { p.peak_rgb = rgb_v; }
        } else if k == "trail" || k == "trail_rgb" {
            let rgb_v, ok, _ = tui_parse_rgb_hex(json::read_string(r, scratch));
            if ok { p.trail_rgb = rgb_v; }
        } else if k == "stops" {
            var sc: i64 = 0;
            var all_str = true;
            json::each_element(r) {
                if sc < 6 && json::peek(r) == '{' {
                    all_str = false;
                    var pos_v: f32 = (sc as f32) / 5.0;
                    var col_v: u32 = 0xFFFFFF;
                    var has_col = false;
                    json::each_member(r) { sk =>
                        if sk == "pos" { pos_v = clamp(json::read_number(r), 0.0, 1.0) as! f32; }
                        else if sk == "color" {
                            let rgb_v, ok, _ = tui_parse_rgb_hex(json::read_string(r, scratch));
                            if ok { col_v = rgb_v; has_col = true; }
                        } else { json::skip(r); }
                    };
                    if has_col {
                        p.stops_pos[sc] = pos_v;
                        p.stops_rgb[sc] = col_v;
                        sc += 1;
                    }
                } else if sc < 6 && json::peek(r) == '"' {
                    let rgb_v, ok, _ = tui_parse_rgb_hex(json::read_string(r, scratch));
                    if ok {
                        p.stops_pos[sc] = 0.0;
                        p.stops_rgb[sc] = rgb_v;
                        sc += 1;
                    }
                } else { json::skip(r); }
            };
            if sc > 0 {
                p.stop_count = sc as! u8;
                if all_str && sc >= 2 {
                    for si in sc { p.stops_pos[si] = (si as f32) / ((sc - 1) as f32); }
                }
            }
        } else { json::skip(r); }
    };
}

fn tui_theme_load_file(reg: TuiThemeRegistry&, path: const u8[:], fallback_name: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    guard read_file(path, raw) && raw.len > 0 else { return false; }

    var entry = TuiThemeEntry { .. };
    if reg.count > 0 {
        entry.chrome = reg.entries[0].chrome;
        entry.palette = reg.entries[0].palette;
    }
    var name_buf: u8[>..] = [];
    var scratch:  u8[>..] = [];
    var r = json::reader(raw[..]);
    var has_section = false;

    json::each_member(r) { k =>
        if k == "name" {
            name_buf.clear();
            name_buf.append(json::read_string(r, scratch));
        } else if k == "chrome" {
            has_section = true;
            tui_read_chrome_json(r, entry.chrome, scratch);
        } else if k == "palette" {
            has_section = true;
            tui_read_palette_json(r, entry.palette, scratch);
        } else { json::skip(r); }
    };

    guard json::finish(r) && has_section else { return false; }
    let nm = if name_buf.len > 0 { name_buf[..] } else { fallback_name };
    guard nm.len > 0 else { return false; }
    tui_theme_add(reg, nm, entry.chrome, entry.palette);
    return true;
}

fn tui_theme_load_dir(reg: TuiThemeRegistry&, themes_dir: const u8[:]) -> i64 {
    guard themes_dir.len > 0 && is_dir(themes_dir) else { return 0; }
    var names: u8[>..] = [];
    guard list_dir(themes_dir, names) else { return 0; }
    var loaded: i64 = 0;
    var start:  i64 = 0;
    for end in (names.len + 1) {
        if end < names.len && names[end] != '\n' { continue; }
        let nm = names[start..end];
        start = end + 1;
        if nm.len > 5 && nm[(nm.len - 5)..] == ".json" {
            let full = str(themes_dir, "/", nm);
            let stem = nm[..(nm.len - 5)];
            if file_exists(full[..]) && tui_theme_load_file(reg, full[..], stem) {
                loaded += 1;
            }
        }
    }
    return loaded;
}
