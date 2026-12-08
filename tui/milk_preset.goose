// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// MilkDrop 1.x `.milk` INI parser, HLSL 2.x strip-and-fallback, and `<data_dir>/milk` registry.
namespace kometa_tui;

import std;
import os;
import kometa_dsp from "..";
import kometa_ipc from "../ipc";

const MILK_MAX_PRESETS: i64 = 256;
const MILK_MAX_WAVES:   i64 = 4;
const MILK_MAX_SHAPES:  i64 = 4;

struct MilkWaveCode {
    enabled:      bool       = false,
    samples:      i32        = 512,
    sep:          i32        = 0,
    b_spectrum:   bool       = false,
    b_use_dots:   bool       = false,
    b_draw_thick: bool       = false,
    b_additive:   bool       = false,
    scaling:      f64        = 1.0,
    smoothing:    f64        = 0.5,
    r:            f64        = 1.0,
    g:            f64        = 1.0,
    b:            f64        = 1.0,
    a:            f64        = 1.0,
    init_eq:      EelProgram = EelProgram { .. },
    per_frame:    EelProgram = EelProgram { .. },
    per_point:    EelProgram = EelProgram { .. },
}

struct MilkShapeCode {
    enabled:       bool       = false,
    sides:         i32        = 4,
    additive:      bool       = false,
    thick_outline: bool       = false,
    textured:      bool       = false,
    num_inst:      i32        = 1,
    x:             f64        = 0.5,
    y:             f64        = 0.5,
    rad:           f64        = 0.1,
    ang:           f64        = 0.0,
    tex_ang:       f64        = 0.0,
    tex_zoom:      f64        = 1.0,
    r:             f64        = 1.0,
    g:             f64        = 0.0,
    b:             f64        = 0.0,
    a:             f64        = 1.0,
    r2:            f64        = 0.0,
    g2:            f64        = 1.0,
    b2:            f64        = 0.0,
    a2:            f64        = 0.0,
    border_r:      f64        = 1.0,
    border_g:      f64        = 1.0,
    border_b:      f64        = 1.0,
    border_a:      f64        = 0.0,
    init_eq:       EelProgram = EelProgram { .. },
    per_frame:     EelProgram = EelProgram { .. },
}

struct MilkPresetSymIdx {
    decay:        i8    = -1,
    wave_x:       i8    = -1,
    wave_y:       i8    = -1,
    wave_mystery: i8    = -1,
    wave_mode:    i8    = -1,
    ob_size:      i8    = -1,
    ob_r:         i8    = -1,
    ob_g:         i8    = -1,
    ob_b:         i8    = -1,
    ob_a:         i8    = -1,
    ib_size:      i8    = -1,
    ib_r:         i8    = -1,
    ib_g:         i8    = -1,
    ib_b:         i8    = -1,
    ib_a:         i8    = -1,
    sample:       i8    = -1,
    value1:       i8    = -1,
    value2:       i8    = -1,
    r:            i8    = -1,
    g:            i8    = -1,
    b:            i8    = -1,
    a:            i8    = -1,
    r2:           i8    = -1,
    g2:           i8    = -1,
    b2:           i8    = -1,
    a2:           i8    = -1,
    border_r:     i8    = -1,
    border_g:     i8    = -1,
    border_b:     i8    = -1,
    border_a:     i8    = -1,
    sides:        i8    = -1,
    additive:     i8    = -1,
    thick:        i8    = -1,
    instance:     i8    = -1,
    t:            i8[8] = [-1; 8],
}

struct MilkPreset {
    name:                  u8[64]           = [0; 64],
    name_len:              u8               = 0,
    path:                  u8[256]          = [0; 256],
    path_len:              u16              = 0,
    decay:                 f64              = 0.98,
    zoom:                  f64              = 1.0,
    rot:                   f64              = 0.0,
    cx:                    f64              = 0.5,
    cy:                    f64              = 0.5,
    dx:                    f64              = 0.0,
    dy:                    f64              = 0.0,
    warp:                  f64              = 1.0,
    sx:                    f64              = 1.0,
    sy:                    f64              = 1.0,
    wave_mode:             i32              = 0,
    wave_scale:            f64              = 1.0,
    wave_smoothing:        f64              = 0.75,
    wave_mystery:          f64              = 0.0,
    wave_x:                f64              = 0.5,
    wave_y:                f64              = 0.5,
    wave_r:                f64              = 1.0,
    wave_g:                f64              = 1.0,
    wave_b:                f64              = 1.0,
    wave_a:                f64              = 1.0,
    wave_use_dots:         bool             = false,
    wave_thick:            bool             = false,
    wave_additive:         bool             = false,
    mod_wave_alpha_by_vol: bool             = false,
    maximize_wave_color:   bool             = true,
    ob_size:               f64              = 0.01,
    ob_r:                  f64              = 0.0,
    ob_g:                  f64              = 0.0,
    ob_b:                  f64              = 0.0,
    ob_a:                  f64              = 0.0,
    ib_size:               f64              = 0.01,
    ib_r:                  f64              = 0.25,
    ib_g:                  f64              = 0.25,
    ib_b:                  f64              = 0.25,
    ib_a:                  f64              = 0.0,
    has_hlsl:              bool             = false,
    sym:                   EelSymTab        = EelSymTab { .. },
    sym_idx:               MilkPresetSymIdx = MilkPresetSymIdx { .. },
    per_frame_init:        EelProgram       = EelProgram { .. },
    per_frame:             EelProgram       = EelProgram { .. },
    per_pixel:             EelProgram       = EelProgram { .. },
    waves:                 MilkWaveCode[4]  = [MilkWaveCode { .. }; 4],
    shapes:                MilkShapeCode[4] = [MilkShapeCode { .. }; 4],
}

struct MilkPresetEntry {
    path:     u8[256] = [0; 256],
    path_len: u16     = 0,
    name:     u8[64]  = [0; 64],
    name_len: u8      = 0,
    has_hlsl: bool    = false,
    valid:    bool    = false,
}

struct MilkPresetRegistry {
    entries:      MilkPresetEntry[256] = [MilkPresetEntry { .. }; 256],
    count:        i64                  = 0,
    scanned:      bool                 = false,
    last_dir:     u8[256]              = [0; 256],
    last_dir_len: u16                  = 0,
}

struct MilkEqBuf {
    buf: u8[2048] = [0; 2048],
    len: i64      = 0,
}

struct MilkEqScratch {
    pf_init: MilkEqBuf    = MilkEqBuf { .. },
    pf:      MilkEqBuf    = MilkEqBuf { .. },
    pp:      MilkEqBuf    = MilkEqBuf { .. },
    w_init:  MilkEqBuf[4] = [MilkEqBuf { .. }; 4],
    w_pf:    MilkEqBuf[4] = [MilkEqBuf { .. }; 4],
    w_pp:    MilkEqBuf[4] = [MilkEqBuf { .. }; 4],
    s_init:  MilkEqBuf[4] = [MilkEqBuf { .. }; 4],
    s_pf:    MilkEqBuf[4] = [MilkEqBuf { .. }; 4],
}

var g_milk_reg:        MilkPresetRegistry = MilkPresetRegistry { .. };
var g_milk_eq_scratch: MilkEqScratch      = MilkEqScratch { .. };
var g_milk_scan_tmp:   MilkPreset         = MilkPreset { .. };

fn milk_preset_entry_name(e: const MilkPresetEntry&) -> const u8[:] {
    return kometa_ipc::ipc_text(e.name[..], e.name_len);
}

fn milk_trim_ws(s: const u8[:]) -> const u8[:] {
    var lo: i64 = 0;
    var hi = s.len;
    while lo < hi && (s[lo] == ' ' || s[lo] == '\t' || s[lo] == '\r' || s[lo] == '\n') { lo += 1; }
    while hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\r' || s[hi - 1] == '\n') { hi -= 1; }
    return s[lo..hi];
}

fn milk_starts_ci(s: const u8[:], pfx: const u8[:]) -> bool {
    guard s.len >= pfx.len else { return false; }
    return eel_eq_ci(s[..pfx.len], pfx);
}

fn milk_parse_f64(raw: const u8[:]) -> f64, bool {
    let s = milk_trim_ws(raw);
    guard s.len > 0 else { return 0.0, false; }
    var pos:  i64 = 0;
    var sign: f64 = 1.0;
    if s[pos] == '-' {
        sign = -1.0;
        pos += 1;
    } else if s[pos] == '+' {
        pos += 1;
    }
    var v: f64 = 0.0;
    var has_d = false;
    while pos < s.len && s[pos] >= '0' && s[pos] <= '9' {
        v = v * 10.0 + (s[pos] - '0');
        pos += 1;
        has_d = true;
    }
    if pos < s.len && s[pos] == '.' {
        pos += 1;
        var frac = 0.1;
        while pos < s.len && s[pos] >= '0' && s[pos] <= '9' {
            v += (s[pos] - '0') * frac;
            frac *= 0.1;
            pos += 1;
            has_d = true;
        }
    }
    guard has_d else { return 0.0, false; }
    if pos < s.len && (s[pos] == 'e' || s[pos] == 'E') {
        pos += 1;
        var es: f64 = 1.0;
        if pos < s.len && (s[pos] == '+' || s[pos] == '-') {
            if s[pos] == '-' { es = -1.0; }
            pos += 1;
        }
        guard pos < s.len && s[pos] >= '0' && s[pos] <= '9' else { return 0.0, false; }
        var ev: f64 = 0.0;
        while pos < s.len && s[pos] >= '0' && s[pos] <= '9' {
            ev = ev * 10.0 + (s[pos] - '0');
            pos += 1;
        }
        v *= kometa_dsp::dsp_pow10(clamp(es * ev, -300.0, 300.0));
    }
    guard pos == s.len else { return 0.0, false; }
    let res = sign * v;
    if kometa_dsp::dsp_is_finite(res) { return res, true; }
    return 0.0, false;
}

fn milk_parse_i32(raw: const u8[:]) -> i32, bool {
    let v, ok = milk_parse_f64(raw);
    guard ok else { return 0, false; }
    return (clamp(v, -2147483647.0, 2147483647.0) as! i32), true;
}

fn milk_parse_bool(raw: const u8[:]) -> bool, bool {
    let s = milk_trim_ws(raw);
    if eel_eq_ci(s, "true") { return true, true; }
    if eel_eq_ci(s, "false") { return false, true; }
    let v, ok = milk_parse_f64(s);
    guard ok else { return false, false; }
    return (if v < 0.0 { -v } else { v }) > 0.5, true;
}

fn milk_eq_scratch_clear(sc: MilkEqScratch&) {
    sc.pf_init.len = 0;
    sc.pf.len = 0;
    sc.pp.len = 0;
    for i in 4 {
        sc.w_init[i].len = 0;
        sc.w_pf[i].len = 0;
        sc.w_pp[i].len = 0;
        sc.s_init[i].len = 0;
        sc.s_pf[i].len = 0;
    }
}

fn milk_append_eq_line(dst: MilkEqBuf&, raw_val: const u8[:]) {
    var s = milk_trim_ws(raw_val);
    guard s.len > 0 else { return; }
    for i in (s.len - 1) {
        if s[i] == '/' && s[i + 1] == '/' {
            s = milk_trim_ws(s[..i]);
            break;
        }
    }
    guard s.len > 0 else { return; }
    let last = s[s.len - 1];
    let need_semi = last != ';' && last != '+' && last != '-' && last != '*' && last != '/'
        && last != '(' && last != ',' && last != '=' && last != '&' && last != '|';
    let extra: i64 = if need_semi { 2 } else { 1 };
    guard dst.len + s.len + extra <= dst.buf.len else { return; }
    for i in s.len {
        dst.buf[dst.len + i] = s[i];
    }
    dst.len += s.len;
    if need_semi {
        dst.buf[dst.len] = ';';
        dst.len += 1;
    }
    dst.buf[dst.len] = '\n';
    dst.len += 1;
}

fn milk_append_wave_eq(sc: MilkEqScratch&, idx: i64, kind: i64, val: const u8[:]) {
    guard idx >= 0 && idx < 4 else { return; }
    if kind == 0 { milk_append_eq_line(sc.w_init[idx], val); }
    else if kind == 1 { milk_append_eq_line(sc.w_pf[idx], val); }
    else { milk_append_eq_line(sc.w_pp[idx], val); }
}

fn milk_append_shape_eq(sc: MilkEqScratch&, idx: i64, is_init: bool, val: const u8[:]) {
    guard idx >= 0 && idx < 4 else { return; }
    if is_init { milk_append_eq_line(sc.s_init[idx], val); }
    else { milk_append_eq_line(sc.s_pf[idx], val); }
}

fn milk_parse_wavecode_kv(w: MilkWaveCode&, fld: const u8[:], val: const u8[:]) -> bool {
    if eel_eq_ci(fld, "enabled") { let b, ok = milk_parse_bool(val); if ok { w.enabled = b; } return true; }
    if eel_eq_ci(fld, "samples") { let n, ok = milk_parse_i32(val); if ok { w.samples = clamp(n, 2, 512); } return true; }
    if eel_eq_ci(fld, "sep") { let n, ok = milk_parse_i32(val); if ok { w.sep = n; } return true; }
    if eel_eq_ci(fld, "bSpectrum") { let b, ok = milk_parse_bool(val); if ok { w.b_spectrum = b; } return true; }
    if eel_eq_ci(fld, "bUseDots") { let b, ok = milk_parse_bool(val); if ok { w.b_use_dots = b; } return true; }
    if eel_eq_ci(fld, "bDrawThick") { let b, ok = milk_parse_bool(val); if ok { w.b_draw_thick = b; } return true; }
    if eel_eq_ci(fld, "bAdditive") { let b, ok = milk_parse_bool(val); if ok { w.b_additive = b; } return true; }
    if eel_eq_ci(fld, "scaling") { let f, ok = milk_parse_f64(val); if ok { w.scaling = f; } return true; }
    if eel_eq_ci(fld, "smoothing") { let f, ok = milk_parse_f64(val); if ok { w.smoothing = f; } return true; }
    if eel_eq_ci(fld, "r") { let f, ok = milk_parse_f64(val); if ok { w.r = f; } return true; }
    if eel_eq_ci(fld, "g") { let f, ok = milk_parse_f64(val); if ok { w.g = f; } return true; }
    if eel_eq_ci(fld, "b") { let f, ok = milk_parse_f64(val); if ok { w.b = f; } return true; }
    if eel_eq_ci(fld, "a") { let f, ok = milk_parse_f64(val); if ok { w.a = f; } return true; }
    return false;
}

fn milk_parse_shapecode_kv(s: MilkShapeCode&, fld: const u8[:], val: const u8[:]) -> bool {
    if eel_eq_ci(fld, "enabled") { let b, ok = milk_parse_bool(val); if ok { s.enabled = b; } return true; }
    if eel_eq_ci(fld, "sides") { let n, ok = milk_parse_i32(val); if ok { s.sides = clamp(n, 3, 64); } return true; }
    if eel_eq_ci(fld, "additive") { let b, ok = milk_parse_bool(val); if ok { s.additive = b; } return true; }
    if eel_eq_ci(fld, "thickOutline") { let b, ok = milk_parse_bool(val); if ok { s.thick_outline = b; } return true; }
    if eel_eq_ci(fld, "textured") { let b, ok = milk_parse_bool(val); if ok { s.textured = b; } return true; }
    if eel_eq_ci(fld, "num_inst") { let n, ok = milk_parse_i32(val); if ok { s.num_inst = clamp(n, 1, 64); } return true; }
    if eel_eq_ci(fld, "x") { let f, ok = milk_parse_f64(val); if ok { s.x = f; } return true; }
    if eel_eq_ci(fld, "y") { let f, ok = milk_parse_f64(val); if ok { s.y = f; } return true; }
    if eel_eq_ci(fld, "rad") { let f, ok = milk_parse_f64(val); if ok { s.rad = f; } return true; }
    if eel_eq_ci(fld, "ang") { let f, ok = milk_parse_f64(val); if ok { s.ang = f; } return true; }
    if eel_eq_ci(fld, "tex_ang") { let f, ok = milk_parse_f64(val); if ok { s.tex_ang = f; } return true; }
    if eel_eq_ci(fld, "tex_zoom") { let f, ok = milk_parse_f64(val); if ok { s.tex_zoom = f; } return true; }
    if eel_eq_ci(fld, "r") { let f, ok = milk_parse_f64(val); if ok { s.r = f; } return true; }
    if eel_eq_ci(fld, "g") { let f, ok = milk_parse_f64(val); if ok { s.g = f; } return true; }
    if eel_eq_ci(fld, "b") { let f, ok = milk_parse_f64(val); if ok { s.b = f; } return true; }
    if eel_eq_ci(fld, "a") { let f, ok = milk_parse_f64(val); if ok { s.a = f; } return true; }
    if eel_eq_ci(fld, "r2") { let f, ok = milk_parse_f64(val); if ok { s.r2 = f; } return true; }
    if eel_eq_ci(fld, "g2") { let f, ok = milk_parse_f64(val); if ok { s.g2 = f; } return true; }
    if eel_eq_ci(fld, "b2") { let f, ok = milk_parse_f64(val); if ok { s.b2 = f; } return true; }
    if eel_eq_ci(fld, "a2") { let f, ok = milk_parse_f64(val); if ok { s.a2 = f; } return true; }
    if eel_eq_ci(fld, "border_r") { let f, ok = milk_parse_f64(val); if ok { s.border_r = f; } return true; }
    if eel_eq_ci(fld, "border_g") { let f, ok = milk_parse_f64(val); if ok { s.border_g = f; } return true; }
    if eel_eq_ci(fld, "border_b") { let f, ok = milk_parse_f64(val); if ok { s.border_b = f; } return true; }
    if eel_eq_ci(fld, "border_a") { let f, ok = milk_parse_f64(val); if ok { s.border_a = f; } return true; }
    return false;
}

fn milk_parse_scalar_kv(out: MilkPreset&, k: const u8[:], v: const u8[:]) -> bool {
    if eel_eq_ci(k, "name") {
        let nm = milk_trim_ws(v);
        if nm.len > 0 { kometa_ipc::ipc_set_text8(out.name[..], out.name_len, nm); }
        return true;
    }
    if eel_eq_ci(k, "fDecay") || eel_eq_ci(k, "decay") { let f, ok = milk_parse_f64(v); if ok { out.decay = f; } return true; }
    if eel_eq_ci(k, "fZoom") || eel_eq_ci(k, "zoom") { let f, ok = milk_parse_f64(v); if ok { out.zoom = f; } return true; }
    if eel_eq_ci(k, "fRot") || eel_eq_ci(k, "rot") { let f, ok = milk_parse_f64(v); if ok { out.rot = f; } return true; }
    if eel_eq_ci(k, "fCx") || eel_eq_ci(k, "cx") { let f, ok = milk_parse_f64(v); if ok { out.cx = f; } return true; }
    if eel_eq_ci(k, "fCy") || eel_eq_ci(k, "cy") { let f, ok = milk_parse_f64(v); if ok { out.cy = f; } return true; }
    if eel_eq_ci(k, "fDx") || eel_eq_ci(k, "dx") { let f, ok = milk_parse_f64(v); if ok { out.dx = f; } return true; }
    if eel_eq_ci(k, "fDy") || eel_eq_ci(k, "dy") { let f, ok = milk_parse_f64(v); if ok { out.dy = f; } return true; }
    if eel_eq_ci(k, "fWarp") || eel_eq_ci(k, "warp") { let f, ok = milk_parse_f64(v); if ok { out.warp = f; } return true; }
    if eel_eq_ci(k, "fSX") || eel_eq_ci(k, "sx") { let f, ok = milk_parse_f64(v); if ok { out.sx = f; } return true; }
    if eel_eq_ci(k, "fSY") || eel_eq_ci(k, "sy") { let f, ok = milk_parse_f64(v); if ok { out.sy = f; } return true; }
    if eel_eq_ci(k, "nWaveMode") || eel_eq_ci(k, "wave_mode") { let n, ok = milk_parse_i32(v); if ok { out.wave_mode = clamp(n, 0, 7); } return true; }
    if eel_eq_ci(k, "fWaveScale") || eel_eq_ci(k, "wave_scale") { let f, ok = milk_parse_f64(v); if ok { out.wave_scale = f; } return true; }
    if eel_eq_ci(k, "fWaveSmoothing") || eel_eq_ci(k, "wave_smoothing") { let f, ok = milk_parse_f64(v); if ok { out.wave_smoothing = f; } return true; }
    if eel_eq_ci(k, "fWaveParam") || eel_eq_ci(k, "wave_mystery") { let f, ok = milk_parse_f64(v); if ok { out.wave_mystery = f; } return true; }
    if eel_eq_ci(k, "fWaveX") || eel_eq_ci(k, "wave_x") { let f, ok = milk_parse_f64(v); if ok { out.wave_x = f; } return true; }
    if eel_eq_ci(k, "fWaveY") || eel_eq_ci(k, "wave_y") { let f, ok = milk_parse_f64(v); if ok { out.wave_y = f; } return true; }
    if eel_eq_ci(k, "fWaveR") || eel_eq_ci(k, "wave_r") { let f, ok = milk_parse_f64(v); if ok { out.wave_r = f; } return true; }
    if eel_eq_ci(k, "fWaveG") || eel_eq_ci(k, "wave_g") { let f, ok = milk_parse_f64(v); if ok { out.wave_g = f; } return true; }
    if eel_eq_ci(k, "fWaveB") || eel_eq_ci(k, "wave_b") { let f, ok = milk_parse_f64(v); if ok { out.wave_b = f; } return true; }
    if eel_eq_ci(k, "fWaveA") || eel_eq_ci(k, "wave_a") { let f, ok = milk_parse_f64(v); if ok { out.wave_a = f; } return true; }
    if eel_eq_ci(k, "bWaveDots") || eel_eq_ci(k, "wave_usedots") { let b, ok = milk_parse_bool(v); if ok { out.wave_use_dots = b; } return true; }
    if eel_eq_ci(k, "bWaveThick") || eel_eq_ci(k, "wave_thick") { let b, ok = milk_parse_bool(v); if ok { out.wave_thick = b; } return true; }
    if eel_eq_ci(k, "bAdditiveWaves") || eel_eq_ci(k, "wave_additive") { let b, ok = milk_parse_bool(v); if ok { out.wave_additive = b; } return true; }
    if eel_eq_ci(k, "bModWaveAlphaByVolume") { let b, ok = milk_parse_bool(v); if ok { out.mod_wave_alpha_by_vol = b; } return true; }
    if eel_eq_ci(k, "bMaximizeWaveColor") { let b, ok = milk_parse_bool(v); if ok { out.maximize_wave_color = b; } return true; }
    if eel_eq_ci(k, "fOuterBorderSize") || eel_eq_ci(k, "ob_size") { let f, ok = milk_parse_f64(v); if ok { out.ob_size = f; } return true; }
    if eel_eq_ci(k, "fOuterBorderR") || eel_eq_ci(k, "ob_r") { let f, ok = milk_parse_f64(v); if ok { out.ob_r = f; } return true; }
    if eel_eq_ci(k, "fOuterBorderG") || eel_eq_ci(k, "ob_g") { let f, ok = milk_parse_f64(v); if ok { out.ob_g = f; } return true; }
    if eel_eq_ci(k, "fOuterBorderB") || eel_eq_ci(k, "ob_b") { let f, ok = milk_parse_f64(v); if ok { out.ob_b = f; } return true; }
    if eel_eq_ci(k, "fOuterBorderA") || eel_eq_ci(k, "ob_a") { let f, ok = milk_parse_f64(v); if ok { out.ob_a = f; } return true; }
    if eel_eq_ci(k, "fInnerBorderSize") || eel_eq_ci(k, "ib_size") { let f, ok = milk_parse_f64(v); if ok { out.ib_size = f; } return true; }
    if eel_eq_ci(k, "fInnerBorderR") || eel_eq_ci(k, "ib_r") { let f, ok = milk_parse_f64(v); if ok { out.ib_r = f; } return true; }
    if eel_eq_ci(k, "fInnerBorderG") || eel_eq_ci(k, "ib_g") { let f, ok = milk_parse_f64(v); if ok { out.ib_g = f; } return true; }
    if eel_eq_ci(k, "fInnerBorderB") || eel_eq_ci(k, "ib_b") { let f, ok = milk_parse_f64(v); if ok { out.ib_b = f; } return true; }
    if eel_eq_ci(k, "fInnerBorderA") || eel_eq_ci(k, "ib_a") { let f, ok = milk_parse_f64(v); if ok { out.ib_a = f; } return true; }
    if eel_eq_ci(k, "MILKDROP_PRESET_VERSION") || eel_eq_ci(k, "fRating") || eel_eq_ci(k, "fGammaAdj")
        || eel_eq_ci(k, "fShader") || eel_eq_ci(k, "fZoomExponent") || eel_eq_ci(k, "fWarpAnimSpeed")
        || eel_eq_ci(k, "fWarpScale") || eel_eq_ci(k, "bTexWrap") || eel_eq_ci(k, "bDarkenCenter")
        || eel_eq_ci(k, "bBrighten") || eel_eq_ci(k, "bDarken") || eel_eq_ci(k, "bSolarize")
        || eel_eq_ci(k, "bInvert") || eel_eq_ci(k, "bMotionBlur") || eel_eq_ci(k, "fVideoEchoAlpha")
        || eel_eq_ci(k, "fVideoEchoZoom") || eel_eq_ci(k, "nVideoEchoOrientation")
        || eel_eq_ci(k, "fModWaveAlphaStart") || eel_eq_ci(k, "fModWaveAlphaEnd")
        || milk_starts_ci(k, "fMotionVectors") || milk_starts_ci(k, "nMotionVectors")
        || milk_starts_ci(k, "bMotionVectors") || milk_starts_ci(k, "psversion") {
        return true;
    }
    return false;
}

fn milk_cache_sym_indices(out: MilkPreset&) {
    let s .= out.sym;
    let si .= out.sym_idx;
    si.decay = eel_sym_find(s, "decay") as! i8;
    si.wave_x = eel_sym_find(s, "wave_x") as! i8;
    si.wave_y = eel_sym_find(s, "wave_y") as! i8;
    si.wave_mystery = eel_sym_find(s, "wave_mystery") as! i8;
    si.wave_mode = eel_sym_find(s, "wave_mode") as! i8;
    si.ob_size = eel_sym_find(s, "ob_size") as! i8;
    si.ob_r = eel_sym_find(s, "ob_r") as! i8;
    si.ob_g = eel_sym_find(s, "ob_g") as! i8;
    si.ob_b = eel_sym_find(s, "ob_b") as! i8;
    si.ob_a = eel_sym_find(s, "ob_a") as! i8;
    si.ib_size = eel_sym_find(s, "ib_size") as! i8;
    si.ib_r = eel_sym_find(s, "ib_r") as! i8;
    si.ib_g = eel_sym_find(s, "ib_g") as! i8;
    si.ib_b = eel_sym_find(s, "ib_b") as! i8;
    si.ib_a = eel_sym_find(s, "ib_a") as! i8;
    si.sample = eel_sym_find(s, "sample") as! i8;
    si.value1 = eel_sym_find(s, "value1") as! i8;
    si.value2 = eel_sym_find(s, "value2") as! i8;
    si.r = eel_sym_find(s, "r") as! i8;
    si.g = eel_sym_find(s, "g") as! i8;
    si.b = eel_sym_find(s, "b") as! i8;
    si.a = eel_sym_find(s, "a") as! i8;
    si.r2 = eel_sym_find(s, "r2") as! i8;
    si.g2 = eel_sym_find(s, "g2") as! i8;
    si.b2 = eel_sym_find(s, "b2") as! i8;
    si.a2 = eel_sym_find(s, "a2") as! i8;
    si.border_r = eel_sym_find(s, "border_r") as! i8;
    si.border_g = eel_sym_find(s, "border_g") as! i8;
    si.border_b = eel_sym_find(s, "border_b") as! i8;
    si.border_a = eel_sym_find(s, "border_a") as! i8;
    si.sides = eel_sym_find(s, "sides") as! i8;
    si.additive = eel_sym_find(s, "additive") as! i8;
    si.thick = eel_sym_find(s, "thick") as! i8;
    si.instance = eel_sym_find(s, "instance") as! i8;
    let tnames: const u8[:][8] = ["t1", "t2", "t3", "t4", "t5", "t6", "t7", "t8"];
    for i in 8 { si.t[i] = eel_sym_find(s, tnames[i]) as! i8; }
}

fn milk_dispatch_kv(out: MilkPreset&, sc: MilkEqScratch&, k: const u8[:], v: const u8[:]) -> bool {
    if milk_starts_ci(k, "warp_") || milk_starts_ci(k, "comp_") {
        out.has_hlsl = true;
        return true;
    }
    if milk_starts_ci(k, "per_frame_init_") {
        milk_append_eq_line(sc.pf_init, v);
        return true;
    }
    if milk_starts_ci(k, "per_frame_") {
        milk_append_eq_line(sc.pf, v);
        return true;
    }
    if milk_starts_ci(k, "per_pixel_") {
        milk_append_eq_line(sc.pp, v);
        return true;
    }
    if k.len > 11 && milk_starts_ci(k, "wavecode_") && k[9] >= '0' && k[9] <= '3' && k[10] == '_' {
        let wi = (k[9] - '0') as i64;
        return milk_parse_wavecode_kv(out.waves[wi], k[11..], v);
    }
    if k.len > 12 && milk_starts_ci(k, "shapecode_") && k[10] >= '0' && k[10] <= '3' && k[11] == '_' {
        let si = (k[10] - '0') as i64;
        return milk_parse_shapecode_kv(out.shapes[si], k[12..], v);
    }
    if k.len > 7 && milk_starts_ci(k, "wave_") && k[5] >= '0' && k[5] <= '3' && k[6] == '_' {
        let wi = (k[5] - '0') as i64;
        let rest = k[7..];
        if milk_starts_ci(rest, "init") { milk_append_wave_eq(sc, wi, 0, v); return true; }
        if milk_starts_ci(rest, "per_frame") { milk_append_wave_eq(sc, wi, 1, v); return true; }
        if milk_starts_ci(rest, "per_point") { milk_append_wave_eq(sc, wi, 2, v); return true; }
    }
    if k.len > 8 && milk_starts_ci(k, "shape_") && k[6] >= '0' && k[6] <= '3' && k[7] == '_' {
        let si = (k[6] - '0') as i64;
        let rest = k[8..];
        if milk_starts_ci(rest, "init") { milk_append_shape_eq(sc, si, true, v); return true; }
        if milk_starts_ci(rest, "per_frame") { milk_append_shape_eq(sc, si, false, v); return true; }
    }
    return milk_parse_scalar_kv(out, k, v);
}

fn milk_compile_preset_eqs(out: MilkPreset&, sc: const MilkEqScratch&) {
    eel_sym_init(out.sym);
    if sc.pf_init.len > 0 { let _ = eel_compile_sym(sc.pf_init.buf[..sc.pf_init.len], out.per_frame_init, out.sym); }
    if sc.pf.len > 0 { let _ = eel_compile_sym(sc.pf.buf[..sc.pf.len], out.per_frame, out.sym); }
    if sc.pp.len > 0 { let _ = eel_compile_sym(sc.pp.buf[..sc.pp.len], out.per_pixel, out.sym); }
    for i in 4 {
        if sc.w_init[i].len > 0 { let _ = eel_compile_sym(sc.w_init[i].buf[..sc.w_init[i].len], out.waves[i].init_eq, out.sym); }
        if sc.w_pf[i].len > 0 { let _ = eel_compile_sym(sc.w_pf[i].buf[..sc.w_pf[i].len], out.waves[i].per_frame, out.sym); }
        if sc.w_pp[i].len > 0 { let _ = eel_compile_sym(sc.w_pp[i].buf[..sc.w_pp[i].len], out.waves[i].per_point, out.sym); }
        if sc.s_init[i].len > 0 { let _ = eel_compile_sym(sc.s_init[i].buf[..sc.s_init[i].len], out.shapes[i].init_eq, out.sym); }
        if sc.s_pf[i].len > 0 { let _ = eel_compile_sym(sc.s_pf[i].buf[..sc.s_pf[i].len], out.shapes[i].per_frame, out.sym); }
    }
    milk_cache_sym_indices(out);
}

// Parses a MilkDrop `.milk` preset INI text into `out`, stripping HLSL `warp_*`/`comp_*` lines.
//
// Example:
//   let ok = milk_parse_preset("[preset00]\nfDecay=0.98\nper_frame_1=zoom=1.02;\n", preset);
fn milk_parse_preset(raw: const u8[:], out: MilkPreset&) -> bool {
    out = MilkPreset { .. };
    guard raw.len > 0 else { return false; }
    var text = raw;
    if text.len >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF {
        text = text[3..];
    }
    milk_eq_scratch_clear(g_milk_eq_scratch);
    var saw_hdr = false;
    var saw_valid = false;
    var start: i64 = 0;
    for end in (text.len + 1) {
        if end < text.len && text[end] != '\n' { continue; }
        let line = milk_trim_ws(text[start..end]);
        start = end + 1;
        if line.len == 0 || line[0] == ';' || (line.len >= 2 && line[0] == '/' && line[1] == '/') {
            continue;
        }
        if line[0] == '[' && line[line.len - 1] == ']' {
            let sec = milk_trim_ws(line[1..(line.len - 1)]);
            if eel_eq_ci(sec, "preset00") { saw_hdr = true; }
            continue;
        }
        let eq = find(line, "=");
        if eq > 0 {
            let k = milk_trim_ws(line[..eq]);
            let v = line[(eq + 1)..];
            if milk_dispatch_kv(out, g_milk_eq_scratch, k, v) {
                saw_valid = true;
            }
        }
    }
    guard saw_hdr || saw_valid else { return false; }
    milk_compile_preset_eqs(out, g_milk_eq_scratch);
    return true;
}

// Scans `dir` for valid `.milk` presets (sorted alphabetically, max 256).
//
// Example:
//   let n = milk_scan_dir(g_milk_reg, "/data/milk");
fn milk_scan_dir(reg: MilkPresetRegistry&, dir: const u8[:]) -> i64 {
    reg.count = 0;
    reg.scanned = true;
    kometa_ipc::ipc_set_text16(reg.last_dir[..], reg.last_dir_len, dir);
    guard dir.len > 0 && is_dir(dir) else { return 0; }
    var names: u8[>..] = [];
    guard list_dir(dir, names) else { return 0; }

    var f_starts: i64[512] = [0; 512];
    var f_ends:   i64[512] = [0; 512];
    var f_cnt:    i64      = 0;
    var start:    i64      = 0;
    for end in (names.len + 1) {
        if end < names.len && names[end] != '\n' { continue; }
        var ae = end;
        if ae > start && names[ae - 1] == '\r' { ae -= 1; }
        let nm = names[start..ae];
        if nm.len > 5 && eel_eq_ci(nm[(nm.len - 5)..], ".milk") && f_cnt < 512 {
            f_starts[f_cnt] = start;
            f_ends[f_cnt] = ae;
            f_cnt += 1;
        }
        start = end + 1;
    }

    for i in 1..f_cnt {
        let ks = f_starts[i];
        let ke = f_ends[i];
        var j = i;
        while j > 0 && vis_plugin_str_gt(names[f_starts[j - 1]..f_ends[j - 1]], names[ks..ke]) {
            f_starts[j] = f_starts[j - 1];
            f_ends[j] = f_ends[j - 1];
            j -= 1;
        }
        f_starts[j] = ks;
        f_ends[j] = ke;
    }
    var raw: u8[>..] = [];
    for i in f_cnt {
        if reg.count >= MILK_MAX_PRESETS { break; }
        let nm = names[f_starts[i]..f_ends[i]];
        let full = str(dir, "/", nm);
        guard full.len <= 256 && file_exists(full[..]) else { continue; }
        raw.clear();
        guard read_file(full[..], raw) && raw.len > 0 && raw.len <= 1048576 else { continue; }
        if milk_parse_preset(raw[..], g_milk_scan_tmp) {
            var e = MilkPresetEntry { .. };
            kometa_ipc::ipc_set_text16(e.path[..], e.path_len, full[..]);
            let stem = nm[..(nm.len - 5)];
            let disp = if g_milk_scan_tmp.name_len > 0 {
                kometa_ipc::ipc_text(g_milk_scan_tmp.name[..], g_milk_scan_tmp.name_len)
            } else {
                stem
            };
            kometa_ipc::ipc_set_text8(e.name[..], e.name_len, disp);
            e.has_hlsl = g_milk_scan_tmp.has_hlsl;
            e.valid = true;
            reg.entries[reg.count] = e;
            reg.count += 1;
        }
    }
    return reg.count;
}
