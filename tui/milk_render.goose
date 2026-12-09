// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose MilkDrop 1.x CPU warp-grid renderer, waveform/shape rasterizer, and 4-slot pool.
namespace kometa_tui;

import std;
import os;
import loon from "../vendor/loon";
import kometa from "..";
import kometa_ipc from "../ipc";

const MILK_MAX_ACTIVE:  i64 = 4;
const MILK_GRID_W:      i64 = 32;
const MILK_GRID_H:      i64 = 24;
const MILK_GRID_STRIDE: i64 = 33;
const MILK_GRID_VERTS:  i64 = 825;

root struct MilkSlotState {
    fb_w:        i32              = 0,
    fb_h:        i32              = 0,
    ping:        bool             = false,
    time_sec:    f64              = 0.0,
    frame_count: i64              = 0,
    bass_att:    f64              = 0.0,
    mid_att:     f64              = 0.0,
    treb_att:    f64              = 0.0,
    vars:        f64[64]          = [0.0; 64],
    wave_t:      f64[32]          = [0.0; 32],
    shape_t:     f64[32]          = [0.0; 32],
    grid_u:      f64[825]         = [0.0; 825],
    grid_v:      f64[825]         = [0.0; 825],
    prev_rgba:   loon::Pixel[>..] = [],
    curr_rgba:   loon::Pixel[>..] = [],
}

struct MilkSlotMeta {
    pane_id:       i64    = -1,
    milk_idx:      i16    = -1,
    loaded:        bool   = false,
    faulted:       bool   = false,
    fault_msg:     u8[64] = [0; 64],
    fault_len:     u8     = 0,
    has_hlsl:      bool   = false,
    pm_active:     bool   = false,
    last_tick:     u64    = 0,
    last_used_seq: u64    = 0,
    last_frame:    u64    = 0,
}

root struct MilkSlotPool {
    slots:      MilkSlotMeta[4] = [MilkSlotMeta { .. }; 4],
    use_seq:    u64             = 0,
    frame_seq:  u64             = 0,
    load_count: u64             = 0,
}

var g_milk_pool:     MilkSlotPool  = MilkSlotPool { .. };
var g_milk_state_0:  MilkSlotState = MilkSlotState { .. };
var g_milk_state_1:  MilkSlotState = MilkSlotState { .. };
var g_milk_state_2:  MilkSlotState = MilkSlotState { .. };
var g_milk_state_3:  MilkSlotState = MilkSlotState { .. };
var g_milk_preset_0: MilkPreset    = MilkPreset { .. };
var g_milk_preset_1: MilkPreset    = MilkPreset { .. };
var g_milk_preset_2: MilkPreset    = MilkPreset { .. };
var g_milk_preset_3: MilkPreset    = MilkPreset { .. };

inline fn milk_clamp_i32(v_in: f64, lo: i32, hi: i32) -> i32 {
    let v = eel_finite(v_in);
    let flo: f64 = lo;
    let fhi: f64 = hi;
    return clamp(v, flo, fhi) as! i32;
}

inline fn milk_color_px(r: f64, g: f64, b: f64, a: f64) -> loon::Pixel {
    let rc = (clamp(eel_finite(r), 0.0, 1.0) * 255.0 + 0.5) as! u8;
    let gc = (clamp(eel_finite(g), 0.0, 1.0) * 255.0 + 0.5) as! u8;
    let bc = (clamp(eel_finite(b), 0.0, 1.0) * 255.0 + 0.5) as! u8;
    let ac = (clamp(eel_finite(a), 0.0, 1.0) * 255.0 + 0.5) as! u8;
    return loon::Pixel { red: rc, green: gc, blue: bc, alpha: ac };
}

inline fn milk_blend_px(dst: loon::Pixel[:], w: i32, h: i32, x: i32, y: i32, px: loon::Pixel, additive: bool) {
    guard x >= 0 && y >= 0 && x < w && y < h && px.alpha > 0 else { return; }
    let idx = (y as i64) * w + x;
    let cur = dst[idx];
    let sa: i32 = px.alpha;
    if additive {
        let r = min(255, cur.red + (px.red * sa) / 255);
        let g = min(255, cur.green + (px.green * sa) / 255);
        let b = min(255, cur.blue + (px.blue * sa) / 255);
        dst[idx] = loon::Pixel { red: r as u8, green: g as u8, blue: b as u8, alpha: 255 };
        return;
    }
    let inv = 255 - sa;
    let r = (px.red * sa + cur.red * inv) / 255;
    let g = (px.green * sa + cur.green * inv) / 255;
    let b = (px.blue * sa + cur.blue * inv) / 255;
    dst[idx] = loon::Pixel { red: r as u8, green: g as u8, blue: b as u8, alpha: 255 };
}

fn milk_draw_line(
    dst:      loon::Pixel[:],
    w:        i32,
    h:        i32,
    x0_in:    i32,
    y0_in:    i32,
    x1_in:    i32,
    y1_in:    i32,
    px:       loon::Pixel,
    additive: bool,
    thick:    bool,
) {
    guard px.alpha > 0 && w > 0 && h > 0 else { return; }
    var x0 = clamp(x0_in, -w, w * 2);
    var y0 = clamp(y0_in, -h, h * 2);
    let x1 = clamp(x1_in, -w, w * 2);
    let y1 = clamp(y1_in, -h, h * 2);
    let dx = abs((x1 as i64) - x0) as! i32;
    let dy = abs((y1 as i64) - y0) as! i32;
    let sx: i32 = if x0 < x1 { 1 } else { -1 };
    let sy: i32 = if y0 < y1 { 1 } else { -1 };
    var err = dx - dy;
    let max_steps = dx + dy + 2;
    for _ in max_steps {
        milk_blend_px(dst, w, h, x0, y0, px, additive);
        if thick {
            milk_blend_px(dst, w, h, x0 + 1, y0, px, additive);
            milk_blend_px(dst, w, h, x0, y0 + 1, px, additive);
        }
        if x0 == x1 && y0 == y1 { break; }
        let e2 = 2 * err;
        if e2 > -dy { err -= dy; x0 += sx; }
        if e2 < dx { err += dx; y0 += sy; }
    }
}

fn milk_draw_border_band(dst: loon::Pixel[:], w: i32, h: i32, off: i32, thick: i32, px: loon::Pixel) {
    guard thick > 0 && px.alpha > 0 else { return; }
    let x0 = off;
    let y0 = off;
    let x1 = w - 1 - off;
    let y1 = h - 1 - off;
    guard x0 <= x1 && y0 <= y1 else { return; }
    for y in y0..(y1 + 1) {
        let in_y_edge = (y - y0 < thick) || (y1 - y < thick);
        for x in x0..(x1 + 1) {
            if in_y_edge || (x - x0 < thick) || (x1 - x < thick) {
                milk_blend_px(dst, w, h, x, y, px, false);
            }
        }
    }
}

fn milk_draw_shape(
    dst:      loon::Pixel[:],
    w:        i32,
    h:        i32,
    cx_n:     f64,
    cy_n:     f64,
    rad_n:    f64,
    ang:      f64,
    sides_in: i32,
    c_in:     loon::Pixel,
    c_out:    loon::Pixel,
    c_border: loon::Pixel,
    additive: bool,
    thick:    bool,
) {
    let sides = clamp(sides_in as i64, 3, 64);
    let r_px = clamp(eel_finite(rad_n), 0.0, 2.0) * min(w, h) * 0.5;
    guard r_px >= 0.5 else { return; }
    let cx = clamp(eel_finite(cx_n), -0.5, 1.5) * (w - 1);
    let cy = (1.0 - clamp(eel_finite(cy_n), -0.5, 1.5)) * (h - 1);

    var vx:    f64[64] = [0.0; 64];
    var vy:    f64[64] = [0.0; 64];
    var min_x: i32     = w - 1;
    var max_x: i32     = 0;
    var min_y: i32     = h - 1;
    var max_y: i32     = 0;
    let step = kometa_dsp::DSP_TAU / sides;
    let ang_w = eel_wrap_tau(ang);
    for i in sides {
        let a = eel_wrap_tau(ang_w + i * step);
        vx[i] = cx + r_px * kometa_dsp::dsp_cos(a);
        vy[i] = cy + r_px * kometa_dsp::dsp_sin(a);
        min_x = min(min_x, milk_clamp_i32(vx[i] - 1.0, 0, w - 1));
        max_x = max(max_x, milk_clamp_i32(vx[i] + 1.0, 0, w - 1));
        min_y = min(min_y, milk_clamp_i32(vy[i] - 1.0, 0, h - 1));
        max_y = max(max_y, milk_clamp_i32(vy[i] + 1.0, 0, h - 1));
    }
    if c_in.alpha > 0 || c_out.alpha > 0 {
        let inv_r2 = 1.0 / max(1.0, r_px * r_px);
        for py in min_y..(max_y + 1) {
            let fy = (py as f64) + 0.5;
            for px in min_x..(max_x + 1) {
                let fx = (px as f64) + 0.5;
                var inside = true;
                for i in sides {
                    let j = (i + 1) % sides;
                    let cross = (vx[j] - vx[i]) * (fy - vy[i]) - (vy[j] - vy[i]) * (fx - vx[i]);
                    if cross < -1e-6 { inside = false; break; }
                }
                if inside {
                    let dx = fx - cx;
                    let dy = fy - cy;
                    let t = clamp(kometa_dsp::dsp_sqrt((dx * dx + dy * dy) * inv_r2), 0.0, 1.0);
                    let u = 1.0 - t;
                    let fill_px = loon::Pixel {
                        red:   (c_in.red * u + c_out.red * t + 0.5) as! u8,
                        green: (c_in.green * u + c_out.green * t + 0.5) as! u8,
                        blue:  (c_in.blue * u + c_out.blue * t + 0.5) as! u8,
                        alpha: (c_in.alpha * u + c_out.alpha * t + 0.5) as! u8,
                    };
                    milk_blend_px(dst, w, h, px, py, fill_px, additive);
                }
            }
        }
    }
    if c_border.alpha > 0 {
        for i in sides {
            let j = (i + 1) % sides;
            milk_draw_line(
                dst, w, h,
                milk_clamp_i32(vx[i], -w, w * 2), milk_clamp_i32(vy[i], -h, h * 2),
                milk_clamp_i32(vx[j], -w, w * 2), milk_clamp_i32(vy[j], -h, h * 2),
                c_border, additive, thick,
            );
        }
    }
}

fn milk_warp_build_grid(
    state:  MilkSlotState&,
    preset: const MilkPreset&,
    f_zoom: f64,
    f_rot:  f64,
    f_cx:   f64,
    f_cy:   f64,
    f_dx:   f64,
    f_dy:   f64,
    f_warp: f64,
    f_sx:   f64,
    f_sy:   f64,
) {
    let run_pp = preset.per_pixel.compiled && preset.per_pixel.op_count > 0;
    let t_sec = state.time_sec;
    for gy in (MILK_GRID_H + 1) {
        let vy = (gy as f64) / MILK_GRID_H;
        let dy0 = vy - 0.5;
        for gx in (MILK_GRID_W + 1) {
            let vx = (gx as f64) / MILK_GRID_W;
            var vz = f_zoom;
            var vr = f_rot;
            var vcx = f_cx;
            var vcy = f_cy;
            var vdx = f_dx;
            var vdy = f_dy;
            var vw = f_warp;
            var vsx = f_sx;
            var vsy = f_sy;
            if run_pp {
                let dx0 = vx - 0.5;
                state.vars[EEL_VAR_X] = vx;
                state.vars[EEL_VAR_Y] = vy;
                state.vars[EEL_VAR_RAD] = kometa_dsp::dsp_sqrt(dx0 * dx0 + dy0 * dy0) * 2.0;
                state.vars[EEL_VAR_ANG] = kometa_dsp::biquad_atan2(dy0, dx0);
                state.vars[EEL_VAR_ZOOM] = f_zoom;
                state.vars[EEL_VAR_ROT] = f_rot;
                state.vars[EEL_VAR_CX] = f_cx;
                state.vars[EEL_VAR_CY] = f_cy;
                state.vars[EEL_VAR_DX] = f_dx;
                state.vars[EEL_VAR_DY] = f_dy;
                state.vars[EEL_VAR_WARP] = f_warp;
                state.vars[EEL_VAR_SX] = f_sx;
                state.vars[EEL_VAR_SY] = f_sy;
                eel_eval(preset.per_pixel, state.vars[..]);
                vz = state.vars[EEL_VAR_ZOOM];
                vr = state.vars[EEL_VAR_ROT];
                vcx = state.vars[EEL_VAR_CX];
                vcy = state.vars[EEL_VAR_CY];
                vdx = state.vars[EEL_VAR_DX];
                vdy = state.vars[EEL_VAR_DY];
                vw = state.vars[EEL_VAR_WARP];
                vsx = state.vars[EEL_VAR_SX];
                vsy = state.vars[EEL_VAR_SY];
            }
            let iz = if (if vz < 0.0 { -vz } else { vz }) > 1e-4 { 1.0 / vz } else { 1.0 };
            let isx = if (if vsx < 0.0 { -vsx } else { vsx }) > 1e-4 { 1.0 / vsx } else { 1.0 };
            let isy = if (if vsy < 0.0 { -vsy } else { vsy }) > 1e-4 { 1.0 / vsy } else { 1.0 };
            let px = (vx - vcx) * iz * isx;
            let py = (vy - vcy) * iz * isy;
            let vr_w = eel_wrap_tau(vr);
            let cs = kometa_dsp::dsp_cos(vr_w);
            let sn = kometa_dsp::dsp_sin(vr_w);
            var u = (px * cs - py * sn) + vcx - vdx;
            var v = (px * sn + py * cs) + vcy - vdy;
            if (if vw < 0.0 { -vw } else { vw }) > 1e-6 {
                u += vw * 0.0035 * kometa_dsp::dsp_sin(eel_wrap_tau(t_sec * 2.1 + vy * 12.0));
                v += vw * 0.0035 * kometa_dsp::dsp_cos(eel_wrap_tau(t_sec * 1.7 + vx * 12.0));
            }
            let vi = gy * MILK_GRID_STRIDE + gx;
            state.grid_u[vi] = eel_finite(u);
            state.grid_v[vi] = eel_finite(v);
        }
    }
}

fn milk_warp_resample(
    src:   const loon::Pixel[:],
    dst:   loon::Pixel[:],
    w:     i32,
    h:     i32,
    gu:    const f64[:],
    gv:    const f64[:],
    decay: f64,
) {
    let decay_q10 = clamp((clamp(eel_finite(decay), 0.0, 1.0) * 1024.0 + 0.5) as! i32, 0, 1024);
    let wf = w as f64;
    let hf = h as f64;
    let max_x = w - 1;
    let max_y = h - 1;
    for py in h {
        let gy_f = clamp(((py + 0.5) / hf) * MILK_GRID_H, 0.0, MILK_GRID_H - 1e-6);
        let gy0 = clamp(gy_f as! i64, 0, MILK_GRID_H - 1);
        let fy = gy_f - gy0;
        let row0 = gy0 * MILK_GRID_STRIDE;
        let row1 = row0 + MILK_GRID_STRIDE;
        let dst_row = (py as i64) * w;
        for px in w {
            let gx_f = clamp(((px + 0.5) / wf) * MILK_GRID_W, 0.0, MILK_GRID_W - 1e-6);
            let gx0 = clamp(gx_f as! i64, 0, MILK_GRID_W - 1);
            let fx = gx_f - gx0;
            let c00 = row0 + gx0;
            let c10 = c00 + 1;
            let c01 = row1 + gx0;
            let c11 = c01 + 1;
            let u0 = gu[c00] + (gu[c10] - gu[c00]) * fx;
            let u1 = gu[c01] + (gu[c11] - gu[c01]) * fx;
            let u = u0 + (u1 - u0) * fy;
            let v0 = gv[c00] + (gv[c10] - gv[c00]) * fx;
            let v1 = gv[c01] + (gv[c11] - gv[c01]) * fx;
            let v = v0 + (v1 - v0) * fy;

            let f_max_x: f64 = max_x;
            let f_max_y: f64 = max_y;
            let sxf = clamp(eel_finite(u * wf - 0.5), 0.0, f_max_x);
            let syf = clamp(eel_finite(v * hf - 0.5), 0.0, f_max_y);
            let sx0 = milk_clamp_i32(eel_floor_val(sxf), 0, max_x);
            let sy0 = milk_clamp_i32(eel_floor_val(syf), 0, max_y);
            let sx1 = min(max_x, sx0 + 1);
            let sy1 = min(max_y, sy0 + 1);
            let wx = milk_clamp_i32((sxf - sx0) * 256.0, 0, 256);
            let wy = milk_clamp_i32((syf - sy0) * 256.0, 0, 256);
            let ix = 256 - wx;
            let iy = 256 - wy;
            let w00 = ix * iy;
            let w10 = wx * iy;
            let w01 = ix * wy;
            let w11 = wx * wy;

            let p00 = src[(sy0 as i64) * w + sx0];
            let p10 = src[(sy0 as i64) * w + sx1];
            let p01 = src[(sy1 as i64) * w + sx0];
            let p11 = src[(sy1 as i64) * w + sx1];
            let r_b = (p00.red * w00 + p10.red * w10 + p01.red * w01 + p11.red * w11) >> 16;
            let g_b = (p00.green * w00 + p10.green * w10 + p01.green * w01 + p11.green * w11) >> 16;
            let b_b = (p00.blue * w00 + p10.blue * w10 + p01.blue * w01 + p11.blue * w11) >> 16;
            dst[dst_row + px] = loon::Pixel {
                red:   ((r_b * decay_q10) >> 10) as u8,
                green: ((g_b * decay_q10) >> 10) as u8,
                blue:  ((b_b * decay_q10) >> 10) as u8,
                alpha: 255,
            };
        }
    }
}

inline fn milk_sym_get(vars: const f64[:], idx: i8, fallback: f64) -> f64 {
    let i = idx as i64;
    if i >= 0 && i < vars.len { return eel_finite(vars[i]); }
    return fallback;
}

inline fn milk_sym_set(vars: f64[:], idx: i8, v: f64) {
    let i = idx as i64;
    if i >= 0 && i < vars.len { vars[i] = eel_finite(v); }
}

fn milk_sample_pcm(vis: const kometa_ipc::DaemonVisPacket&, t: f64) -> f64, f64 {
    let u = clamp(eel_finite(t), 0.0, 1.0);
    if vis.pcm_len >= 2 {
        let n = clamp(vis.pcm_len as i64, 2, 512);
        let idx = clamp((u * (n - 1) + 0.5) as! i64, 0, n - 1);
        return vis.pcm_l_q[idx] * (1.0 / 32768.0), vis.pcm_r_q[idx] * (1.0 / 32768.0);
    }
    if vis.scope_len >= 2 {
        let n = clamp(vis.scope_len as i64, 2, 64);
        let idx = clamp((u * (n - 1) + 0.5) as! i64, 0, n - 1);
        return vis.scope_q[idx] * (1.0 / 127.0), vis.scope_r_q[idx] * (1.0 / 127.0);
    }
    return 0.0, 0.0;
}

fn milk_draw_custom_shapes(state: MilkSlotState&, preset: const MilkPreset&, dst: loon::Pixel[:], w: i32, h: i32) {
    let si .= preset.sym_idx;
    for k in MILK_MAX_SHAPES {
        let sh .= preset.shapes[k];
        if !sh.enabled { continue; }
        let t_off = k * 8;
        for ti in 8 { milk_sym_set(state.vars[..], si.t[ti], state.shape_t[t_off + ti]); }
        if state.frame_count == 1 && sh.init_eq.compiled {
            eel_eval(sh.init_eq, state.vars[..]);
        }
        let n_inst = clamp(sh.num_inst as i64, 1, 64);
        for inst in n_inst {
            state.vars[EEL_VAR_X] = sh.x;
            state.vars[EEL_VAR_Y] = sh.y;
            state.vars[EEL_VAR_RAD] = sh.rad;
            state.vars[EEL_VAR_ANG] = sh.ang;
            milk_sym_set(state.vars[..], si.sides, sh.sides);
            milk_sym_set(state.vars[..], si.r, sh.r);
            milk_sym_set(state.vars[..], si.g, sh.g);
            milk_sym_set(state.vars[..], si.b, sh.b);
            milk_sym_set(state.vars[..], si.a, sh.a);
            milk_sym_set(state.vars[..], si.r2, sh.r2);
            milk_sym_set(state.vars[..], si.g2, sh.g2);
            milk_sym_set(state.vars[..], si.b2, sh.b2);
            milk_sym_set(state.vars[..], si.a2, sh.a2);
            milk_sym_set(state.vars[..], si.border_r, sh.border_r);
            milk_sym_set(state.vars[..], si.border_g, sh.border_g);
            milk_sym_set(state.vars[..], si.border_b, sh.border_b);
            milk_sym_set(state.vars[..], si.border_a, sh.border_a);
            milk_sym_set(state.vars[..], si.additive, if sh.additive { 1.0 } else { 0.0 });
            milk_sym_set(state.vars[..], si.thick, if sh.thick_outline { 1.0 } else { 0.0 });
            milk_sym_set(state.vars[..], si.instance, inst);
            if sh.per_frame.compiled { eel_eval(sh.per_frame, state.vars[..]); }
            let c_in = milk_color_px(
                milk_sym_get(state.vars[..], si.r, sh.r), milk_sym_get(state.vars[..], si.g, sh.g),
                milk_sym_get(state.vars[..], si.b, sh.b), milk_sym_get(state.vars[..], si.a, sh.a),
            );
            let c_out = milk_color_px(
                milk_sym_get(state.vars[..], si.r2, sh.r2), milk_sym_get(state.vars[..], si.g2, sh.g2),
                milk_sym_get(state.vars[..], si.b2, sh.b2), milk_sym_get(state.vars[..], si.a2, sh.a2),
            );
            let c_bd = milk_color_px(
                milk_sym_get(state.vars[..], si.border_r, sh.border_r), milk_sym_get(state.vars[..], si.border_g, sh.border_g),
                milk_sym_get(state.vars[..], si.border_b, sh.border_b), milk_sym_get(state.vars[..], si.border_a, sh.border_a),
            );
            let add_f = milk_sym_get(state.vars[..], si.additive, if sh.additive { 1.0 } else { 0.0 }) > 0.5;
            let thk_f = milk_sym_get(state.vars[..], si.thick, if sh.thick_outline { 1.0 } else { 0.0 }) > 0.5;
            let sides_v = milk_clamp_i32(milk_sym_get(state.vars[..], si.sides, sh.sides), 3, 64);
            milk_draw_shape(
                dst, w, h, state.vars[EEL_VAR_X], state.vars[EEL_VAR_Y],
                state.vars[EEL_VAR_RAD], state.vars[EEL_VAR_ANG], sides_v,
                c_in, c_out, c_bd, add_f, thk_f,
            );
        }
        for ti in 8 { state.shape_t[t_off + ti] = milk_sym_get(state.vars[..], si.t[ti], state.shape_t[t_off + ti]); }
    }
}

fn milk_draw_custom_waves(
    state:  MilkSlotState&,
    preset: const MilkPreset&,
    vis:    const kometa_ipc::DaemonVisPacket&,
    dst:    loon::Pixel[:],
    w:      i32,
    h:      i32,
) {
    let si .= preset.sym_idx;
    let bc = clamp(vis.band_count as i64, 1, 64);
    for k in MILK_MAX_WAVES {
        let wv .= preset.waves[k];
        if !wv.enabled { continue; }
        let t_off = k * 8;
        for ti in 8 { milk_sym_set(state.vars[..], si.t[ti], state.wave_t[t_off + ti]); }
        if state.frame_count == 1 && wv.init_eq.compiled {
            eel_eval(wv.init_eq, state.vars[..]);
        }
        milk_sym_set(state.vars[..], si.r, wv.r);
        milk_sym_set(state.vars[..], si.g, wv.g);
        milk_sym_set(state.vars[..], si.b, wv.b);
        milk_sym_set(state.vars[..], si.a, wv.a);
        if wv.per_frame.compiled { eel_eval(wv.per_frame, state.vars[..]); }
        let fr = milk_sym_get(state.vars[..], si.r, wv.r);
        let fg = milk_sym_get(state.vars[..], si.g, wv.g);
        let fb = milk_sym_get(state.vars[..], si.b, wv.b);
        let fa = milk_sym_get(state.vars[..], si.a, wv.a);

        let n = clamp(wv.samples as i64, 2, 512);
        var prev_px: i32 = 0;
        var prev_py: i32 = 0;
        for pi in n {
            let smp = (pi as f64) / (n - 1);
            var v1: f64 = 0.0;
            var v2: f64 = 0.0;
            if wv.b_spectrum {
                let bi = clamp((smp * (bc - 1) + 0.5) as! i64, 0, bc - 1);
                v1 = vis.levels_l_q[bi] / 255.0;
                v2 = vis.levels_r_q[bi] / 255.0;
            } else {
                let l_s, r_s = milk_sample_pcm(vis, smp);
                v1 = l_s * wv.scaling;
                v2 = r_s * wv.scaling;
            }
            state.vars[EEL_VAR_X] = smp;
            state.vars[EEL_VAR_Y] = 0.5 + v1 * 0.25;
            milk_sym_set(state.vars[..], si.sample, smp);
            milk_sym_set(state.vars[..], si.value1, v1);
            milk_sym_set(state.vars[..], si.value2, v2);
            milk_sym_set(state.vars[..], si.r, fr);
            milk_sym_set(state.vars[..], si.g, fg);
            milk_sym_set(state.vars[..], si.b, fb);
            milk_sym_set(state.vars[..], si.a, fa);
            if wv.per_point.compiled { eel_eval(wv.per_point, state.vars[..]); }
            let px = milk_clamp_i32(eel_finite(state.vars[EEL_VAR_X]) * (w - 1) + 0.5, -w, w * 2);
            let py = milk_clamp_i32((1.0 - eel_finite(state.vars[EEL_VAR_Y])) * (h - 1) + 0.5, -h, h * 2);
            let c = milk_color_px(
                milk_sym_get(state.vars[..], si.r, fr), milk_sym_get(state.vars[..], si.g, fg),
                milk_sym_get(state.vars[..], si.b, fb), milk_sym_get(state.vars[..], si.a, fa),
            );
            if wv.b_use_dots || pi == 0 {
                milk_blend_px(dst, w, h, px, py, c, wv.b_additive);
                if wv.b_draw_thick {
                    milk_blend_px(dst, w, h, px + 1, py, c, wv.b_additive);
                }
            } else {
                milk_draw_line(dst, w, h, prev_px, prev_py, px, py, c, wv.b_additive, wv.b_draw_thick);
            }
            prev_px = px;
            prev_py = py;
        }
        for ti in 8 { state.wave_t[t_off + ti] = milk_sym_get(state.vars[..], si.t[ti], state.wave_t[t_off + ti]); }
    }
}

fn milk_draw_main_wave(
    dst:      loon::Pixel[:],
    w:        i32,
    h:        i32,
    vis:      const kometa_ipc::DaemonVisPacket&,
    mode:     i32,
    scale:    f64,
    mystery:  f64,
    wx:       f64,
    wy:       f64,
    px_col:   loon::Pixel,
    dots:     bool,
    thick:    bool,
    additive: bool,
    time_sec: f64,
) {
    guard px_col.alpha > 0 && w >= 2 && h >= 2 else { return; }
    let n_pts: i64 = clamp(if vis.pcm_len >= 2 { vis.pcm_len as i64 } else if vis.scope_len >= 2 { vis.scope_len as i64 } else { 64 }, 16, 256);
    let sc = clamp(eel_finite(scale), 0.0, 4.0) * 0.35;
    let wm = clamp(mode, 0, 7);
    let wf = (w - 1) as f64;
    let hf = (h - 1) as f64;

    var prev_x0: i32 = 0;
    var prev_y0: i32 = 0;
    var prev_x1: i32 = 0;
    var prev_y1: i32 = 0;
    for i in n_pts {
        let t = (i as f64) / (n_pts - 1);
        let s_l, s_r = milk_sample_pcm(vis, t);
        let l = s_l * sc;
        let r = s_r * sc;
        var nx0: f64 = wx;
        var ny0: f64 = wy;
        var dual = false;
        var nx1: f64 = wx;
        var ny1: f64 = wy;
        if wm == 0 {
            let rad = 0.25 + 0.1 * mystery + l * 0.8;
            let ang = eel_wrap_tau(t * kometa_dsp::DSP_TAU + time_sec * 0.5);
            nx0 = wx + rad * kometa_dsp::dsp_cos(ang);
            ny0 = wy + rad * kometa_dsp::dsp_sin(ang);
        } else if wm == 1 {
            let ang = eel_wrap_tau(t * kometa_dsp::DSP_TAU * (1.0 + mystery));
            nx0 = wx + (0.28 + l * 0.7) * kometa_dsp::dsp_cos(ang);
            ny0 = wy + (0.28 + r * 0.7) * kometa_dsp::dsp_sin(eel_wrap_tau(ang * 2.0 + time_sec));
        } else if wm == 2 {
            nx0 = wx + l * 1.1;
            ny0 = wy + r * 1.1;
        } else if wm == 3 {
            let ang = eel_wrap_tau(t * kometa_dsp::DSP_TAU + l * 2.5);
            let rad = 0.05 + (if r < 0.0 { -r } else { r }) * 1.2;
            nx0 = wx + rad * kometa_dsp::dsp_cos(ang);
            ny0 = wy + rad * kometa_dsp::dsp_sin(ang);
        } else if wm == 4 {
            nx0 = t;
            ny0 = wy + l;
        } else if wm == 5 {
            dual = true;
            nx0 = t;
            ny0 = wy - 0.14 + l;
            nx1 = t;
            ny1 = wy + 0.14 + r;
        } else if wm == 6 {
            nx0 = t;
            ny0 = wy + (l - r) * 0.8 + 0.15 * mystery * kometa_dsp::dsp_sin(t * 12.0);
        } else {
            dual = true;
            nx0 = wx - 0.22 + l;
            ny0 = t;
            nx1 = wx + 0.22 + r;
            ny1 = t;
        }
        let x0 = milk_clamp_i32(nx0 * wf + 0.5, -w, w * 2);
        let y0 = milk_clamp_i32((1.0 - ny0) * hf + 0.5, -h, h * 2);
        if dots || i == 0 {
            milk_blend_px(dst, w, h, x0, y0, px_col, additive);
        } else {
            milk_draw_line(dst, w, h, prev_x0, prev_y0, x0, y0, px_col, additive, thick);
        }
        prev_x0 = x0;
        prev_y0 = y0;
        if dual {
            let x1 = milk_clamp_i32(nx1 * wf + 0.5, -w, w * 2);
            let y1 = milk_clamp_i32((1.0 - ny1) * hf + 0.5, -h, h * 2);
            if dots || i == 0 {
                milk_blend_px(dst, w, h, x1, y1, px_col, additive);
            } else {
                milk_draw_line(dst, w, h, prev_x1, prev_y1, x1, y1, px_col, additive, thick);
            }
            prev_x1 = x1;
            prev_y1 = y1;
        }
    }
}

fn milk_render_into(
    state:  MilkSlotState&,
    preset: const MilkPreset&,
    vis:    const kometa_ipc::DaemonVisPacket&,
    dt_ms:  f32,
    dst:    loon::Pixel[:],
    w:      i32,
    h:      i32,
) {
    let dt_sec = clamp(eel_finite(dt_ms) * 0.001, 0.001, 0.25);
    state.time_sec += dt_sec;
    state.frame_count += 1;
    let bass = (vis.bass_energy as f64) * (2.5 / 255.0);
    let mid = (vis.mid_energy as f64) * (2.5 / 255.0);
    let treb = (vis.high_energy as f64) * (2.5 / 255.0);
    state.bass_att = state.bass_att * 0.88 + bass * 0.12;
    state.mid_att = state.mid_att * 0.88 + mid * 0.12;
    state.treb_att = state.treb_att * 0.88 + treb * 0.12;

    let v .= state.vars;
    v[EEL_VAR_TIME] = state.time_sec;
    v[EEL_VAR_FRAME] = state.frame_count;
    v[EEL_VAR_FPS] = 1.0 / dt_sec;
    v[EEL_VAR_BASS] = bass;
    v[EEL_VAR_MID] = mid;
    v[EEL_VAR_TREB] = treb;
    v[EEL_VAR_BASS_ATT] = state.bass_att;
    v[EEL_VAR_MID_ATT] = state.mid_att;
    v[EEL_VAR_TREB_ATT] = state.treb_att;
    v[EEL_VAR_ZOOM] = preset.zoom;
    v[EEL_VAR_ROT] = preset.rot;
    v[EEL_VAR_CX] = preset.cx;
    v[EEL_VAR_CY] = preset.cy;
    v[EEL_VAR_DX] = preset.dx;
    v[EEL_VAR_DY] = preset.dy;
    v[EEL_VAR_WARP] = preset.warp;
    v[EEL_VAR_SX] = preset.sx;
    v[EEL_VAR_SY] = preset.sy;
    v[EEL_VAR_WAVE_R] = preset.wave_r;
    v[EEL_VAR_WAVE_G] = preset.wave_g;
    v[EEL_VAR_WAVE_B] = preset.wave_b;
    v[EEL_VAR_WAVE_A] = preset.wave_a;
    let si .= preset.sym_idx;
    milk_sym_set(v[..], si.decay, preset.decay);
    milk_sym_set(v[..], si.wave_x, preset.wave_x);
    milk_sym_set(v[..], si.wave_y, preset.wave_y);
    milk_sym_set(v[..], si.wave_mystery, preset.wave_mystery);
    milk_sym_set(v[..], si.wave_mode, preset.wave_mode);
    milk_sym_set(v[..], si.ob_size, preset.ob_size);
    milk_sym_set(v[..], si.ob_r, preset.ob_r);
    milk_sym_set(v[..], si.ob_g, preset.ob_g);
    milk_sym_set(v[..], si.ob_b, preset.ob_b);
    milk_sym_set(v[..], si.ob_a, preset.ob_a);
    milk_sym_set(v[..], si.ib_size, preset.ib_size);
    milk_sym_set(v[..], si.ib_r, preset.ib_r);
    milk_sym_set(v[..], si.ib_g, preset.ib_g);
    milk_sym_set(v[..], si.ib_b, preset.ib_b);
    milk_sym_set(v[..], si.ib_a, preset.ib_a);

    if state.frame_count == 1 && preset.per_frame_init.compiled {
        eel_eval(preset.per_frame_init, v[..]);
    }
    if preset.per_frame.compiled {
        eel_eval(preset.per_frame, v[..]);
    }

    let f_zoom = v[EEL_VAR_ZOOM];
    let f_rot = v[EEL_VAR_ROT];
    let f_cx = v[EEL_VAR_CX];
    let f_cy = v[EEL_VAR_CY];
    let f_dx = v[EEL_VAR_DX];
    let f_dy = v[EEL_VAR_DY];
    let f_warp = v[EEL_VAR_WARP];
    let f_sx = v[EEL_VAR_SX];
    let f_sy = v[EEL_VAR_SY];
    let f_decay = milk_sym_get(v[..], si.decay, preset.decay);
    let f_wr = v[EEL_VAR_WAVE_R];
    let f_wg = v[EEL_VAR_WAVE_G];
    let f_wb = v[EEL_VAR_WAVE_B];
    let f_wa = v[EEL_VAR_WAVE_A];
    let f_wx = milk_sym_get(v[..], si.wave_x, preset.wave_x);
    let f_wy = milk_sym_get(v[..], si.wave_y, preset.wave_y);
    let f_wm = milk_sym_get(v[..], si.wave_mystery, preset.wave_mystery);
    let f_wmode = milk_clamp_i32(milk_sym_get(v[..], si.wave_mode, preset.wave_mode), 0, 7);
    let f_ob_sz = milk_sym_get(v[..], si.ob_size, preset.ob_size);
    let f_ob_px = milk_color_px(
        milk_sym_get(v[..], si.ob_r, preset.ob_r), milk_sym_get(v[..], si.ob_g, preset.ob_g),
        milk_sym_get(v[..], si.ob_b, preset.ob_b), milk_sym_get(v[..], si.ob_a, preset.ob_a),
    );
    let f_ib_sz = milk_sym_get(v[..], si.ib_size, preset.ib_size);
    let f_ib_px = milk_color_px(
        milk_sym_get(v[..], si.ib_r, preset.ib_r), milk_sym_get(v[..], si.ib_g, preset.ib_g),
        milk_sym_get(v[..], si.ib_b, preset.ib_b), milk_sym_get(v[..], si.ib_a, preset.ib_a),
    );

    milk_warp_build_grid(state, preset, f_zoom, f_rot, f_cx, f_cy, f_dx, f_dy, f_warp, f_sx, f_sy);
    let total_px = (w as i64) * h;
    if state.ping {
        milk_warp_resample(state.curr_rgba[..total_px], dst, w, h, state.grid_u[..], state.grid_v[..], f_decay);
    } else {
        milk_warp_resample(state.prev_rgba[..total_px], dst, w, h, state.grid_u[..], state.grid_v[..], f_decay);
    }

    let min_dim = min(w, h) as f64;
    let ob_t = clamp((clamp(eel_finite(f_ob_sz), 0.0, 0.5) * min_dim * 0.5 + 0.5) as! i32, 0, min(w, h) / 2);
    let ib_t = clamp((clamp(eel_finite(f_ib_sz), 0.0, 0.5) * min_dim * 0.5 + 0.5) as! i32, 0, max(0, min(w, h) / 2 - ob_t));
    if f_ob_sz > 0.0 && f_ob_px.alpha > 0 { milk_draw_border_band(dst, w, h, 0, ob_t, f_ob_px); }
    if f_ib_sz > 0.0 && f_ib_px.alpha > 0 { milk_draw_border_band(dst, w, h, ob_t, ib_t, f_ib_px); }

    milk_draw_custom_shapes(state, preset, dst, w, h);
    milk_draw_custom_waves(state, preset, vis, dst, w, h);
    let m_col = milk_color_px(f_wr, f_wg, f_wb, f_wa);
    milk_draw_main_wave(
        dst, w, h, vis, f_wmode, preset.wave_scale, f_wm, f_wx, f_wy,
        m_col, preset.wave_use_dots, preset.wave_thick, preset.wave_additive, state.time_sec,
    );
}

// Renders one MilkDrop 1.x frame (per_frame/per_pixel EEL2, 32x24 warp feedback, borders,
// custom shapes/waves, and main PCM waveform) into `surface`.
//
// Example:
//   milk_render_frame(state, preset, vis, 16.6, surf);
fn milk_render_frame(
    state:   MilkSlotState&,
    preset:  const MilkPreset&,
    vis:     const kometa_ipc::DaemonVisPacket&,
    dt_ms:   f32,
    surface: loon::Surface&,
) {
    let w = surface.width;
    let h = surface.height;
    guard w >= 1 && h >= 1 && (w as i64) * h <= loon::MAX_SURFACE_PIXELS else { return; }
    let total_px = (w as i64) * h;
    guard surface.pixels.len >= total_px else { return; }

    if state.fb_w != w || state.fb_h != h || state.prev_rgba.len < total_px || state.curr_rgba.len < total_px {
        state.prev_rgba.clear();
        state.curr_rgba.clear();
        let blk = loon::Pixel { red: 0, green: 0, blue: 0, alpha: 255 };
        for _ in total_px {
            state.prev_rgba.push(blk);
            state.curr_rgba.push(blk);
        }
        state.fb_w = w;
        state.fb_h = h;
        state.ping = false;
    }

    milk_render_into(state, preset, vis, dt_ms, surface.pixels[..total_px], w, h);
    if state.ping {
        state.prev_rgba[..total_px].copy_from(surface.pixels[..total_px]);
    } else {
        state.curr_rgba[..total_px].copy_from(surface.pixels[..total_px]);
    }
    state.ping = !state.ping;
}

fn milk_state_reset(st: MilkSlotState&) {
    st.fb_w = 0;
    st.fb_h = 0;
    st.ping = false;
    st.time_sec = 0.0;
    st.frame_count = 0;
    st.bass_att = 0.0;
    st.mid_att = 0.0;
    st.treb_att = 0.0;
    st.vars = [0.0; 64];
    st.wave_t = [0.0; 32];
    st.shape_t = [0.0; 32];
    st.prev_rgba.clear();
    st.curr_rgba.clear();
}

fn milk_pool_free_slot(pool: MilkSlotPool&, slot_idx: i64) {
    guard slot_idx >= 0 && slot_idx < MILK_MAX_ACTIVE else { return; }
    pool.slots[slot_idx] = MilkSlotMeta { .. };
    pm_bridge_release_slot(g_pm_bridge, slot_idx);
    if slot_idx == 0 { milk_state_reset(g_milk_state_0); g_milk_preset_0 = MilkPreset { .. }; }
    else if slot_idx == 1 { milk_state_reset(g_milk_state_1); g_milk_preset_1 = MilkPreset { .. }; }
    else if slot_idx == 2 { milk_state_reset(g_milk_state_2); g_milk_preset_2 = MilkPreset { .. }; }
    else { milk_state_reset(g_milk_state_3); g_milk_preset_3 = MilkPreset { .. }; }
}

fn milk_pool_free_all(pool: MilkSlotPool&) {
    for i in MILK_MAX_ACTIVE { milk_pool_free_slot(pool, i); }
    pool.use_seq = 0;
    pool.frame_seq = 0;
    pool.load_count = 0;
}

// Advances the frame stamp and pre-marks slots owned by currently visible `MilkDropSlot` leaves.
fn milk_begin_frame(pool: MilkSlotPool&, layout: const VisLayoutState&) {
    pool.frame_seq += 1;
    let cur_frame = pool.frame_seq;
    for i in VIS_MAX_NODES {
        if layout.nodes[i].kind != VisNodeKind.Leaf { continue; }
        if layout.nodes[i].widget != VisWidgetKind.MilkDropSlot { continue; }
        let r = layout.leaf_rects[i];
        if r.width <= 0 || r.height <= 0 { continue; }
        if layout.solo_zoom && (i as! i8) != layout.active_leaf { continue; }
        for k in MILK_MAX_ACTIVE {
            let s .= pool.slots[k];
            if s.pane_id == i && (s.loaded || s.faulted) {
                s.last_frame = cur_frame;
            }
        }
    }
}

fn milk_acquire_slot(pool: MilkSlotPool&, pane_id: i64, milk_idx: i16) -> i64, bool {
    pool.use_seq += 1;
    let cur_seq = pool.use_seq;
    let cur_frame = pool.frame_seq;
    for i in MILK_MAX_ACTIVE {
        let s .= pool.slots[i];
        if s.pane_id == pane_id && s.milk_idx == milk_idx {
            s.last_used_seq = cur_seq;
            s.last_frame = cur_frame;
            return i, true;
        }
    }
    for i in MILK_MAX_ACTIVE {
        let s .= pool.slots[i];
        if s.pane_id == pane_id {
            s.last_used_seq = cur_seq;
            s.last_frame = cur_frame;
            return i, true;
        }
    }
    for i in MILK_MAX_ACTIVE {
        let s .= pool.slots[i];
        if !s.loaded && !s.faulted && s.milk_idx < 0 {
            s.pane_id = pane_id;
            s.last_used_seq = cur_seq;
            s.last_frame = cur_frame;
            return i, true;
        }
    }
    var lru:      i64 = -1;
    var best_seq: u64 = 0xFFFFFFFFFFFFFFFF;
    for i in MILK_MAX_ACTIVE {
        let s .= pool.slots[i];
        if cur_frame > 0 && s.last_frame == cur_frame { continue; }
        if s.last_used_seq < best_seq { best_seq = s.last_used_seq; lru = i; }
    }
    guard lru >= 0 else { return -1, false; }
    milk_pool_free_slot(pool, lru);
    pool.slots[lru].pane_id = pane_id;
    pool.slots[lru].last_used_seq = cur_seq;
    pool.slots[lru].last_frame = cur_frame;
    return lru, true;
}

fn milk_slot_step_and_render(
    slot:     MilkSlotMeta&,
    state:    MilkSlotState&,
    preset:   MilkPreset&,
    load_cnt: u64&,
    entry:    const MilkPresetEntry&,
    milk_idx: i16,
    vis:      const kometa_ipc::DaemonVisPacket&,
    dt_ms:    f32,
    surf:     loon::Surface&,
) -> bool {
    if slot.faulted && slot.milk_idx == milk_idx { return false; }
    if !slot.loaded || slot.milk_idx != milk_idx {
        slot.milk_idx = milk_idx;
        load_cnt += 1;
        milk_state_reset(state);
        var raw: u8[>..] = [];
        let path = kometa_ipc::ipc_text(entry.path[..], entry.path_len);
        guard read_file(path, raw) && raw.len > 0 && milk_parse_preset(raw[..], preset) else {
            slot.faulted = true;
            slot.loaded = false;
            kometa_ipc::ipc_set_text8(slot.fault_msg[..], slot.fault_len, "preset load failed");
            return false;
        }
        slot.has_hlsl = preset.has_hlsl;
        slot.loaded = true;
        slot.faulted = false;
        slot.fault_len = 0;
    }
    milk_render_frame(state, preset, vis, dt_ms, surf);
    return true;
}

fn milk_slot_title(entry: const MilkPresetEntry&, used_pm: bool) -> u8[>..] {
    let p_name = milk_preset_entry_name(entry);
    if entry.has_hlsl && !used_pm {
        return str(" MilkDrop [1.x]: ", p_name, " ");
    }
    return str(" MilkDrop: ", p_name, " ");
}

// Renders a `VisWidgetKind.MilkDropSlot` leaf panel, preferring `projectM` when available and falling back to CPU 1.x.
fn milk_render_slot(
    frame:     loon::Frame&,
    area:      loon::Rect,
    node:      const VisSplitNode&,
    m:         const TuiModel&,
    pal:       const VisPalette&,
    pane_idx:  i64,
    is_active: bool,
) {
    let _ = pal;
    if g_milk_reg.count <= 0 {
        let box = tui_vis_panel(frame, area, " MilkDrop Shader ", is_active, false);
        guard box.width >= 6 && box.height >= 1 else { return; }
        let dir = kometa_ipc::ipc_text(g_milk_reg.last_dir[..], g_milk_reg.last_dir_len);
        tui_draw_empty_slot_hint(frame, box, "No .milk presets in milk/", "No .milk presets", "No .milk", dir, "Drop .milk files here (+ opt projectM-4)");
        return;
    }
    let cnt = g_milk_reg.count;
    let midx = ((node.milk_idx % cnt) + cnt) % cnt;
    let entry .= g_milk_reg.entries[midx];
    let inner_box = loon::inner(area, loon::Insets { 1, 1, 1, 1 });
    if inner_box.width < 4 || inner_box.height < 1 {
        let title = milk_slot_title(entry, false);
        let _ = tui_vis_panel(frame, area, title[..], is_active, false);
        return;
    }

    let slot_idx, ok_slot = milk_acquire_slot(g_milk_pool, pane_idx, midx as! i16);
    if !ok_slot {
        let title = milk_slot_title(entry, false);
        let box = tui_vis_panel(frame, area, title[..], is_active, false);
        let busy = if box.width >= 28 { "Max 4 active MilkDrop panes" } else { "4/4 Milk busy" };
        let tx = box.x + max(0, (box.width - (busy.len as i32)) / 2);
        loon::text(frame, box, tx, box.y + box.height / 2, busy, tui_warn_style());
        return;
    }
    let audio_active = (m.snap.playing && !m.snap.paused) || (!m.snap.playing && m.vis.playing && !m.vis.paused);
    let slot .= g_milk_pool.slots[slot_idx];
    var dt_ms: f32 = 0.0;
    if audio_active {
        if slot.last_tick == 0 {
            dt_ms = 33.333;
            slot.last_tick = max(1, m.vis_tick);
        } else if m.vis_tick > slot.last_tick {
            dt_ms = clamp((m.vis_tick - slot.last_tick) as f32 * 33.333, 1.0, 250.0);
            slot.last_tick = m.vis_tick;
        } else if m.vis_tick == 0 {
            dt_ms = 16.667;
        }
    }
    let smode = tui_vis_surface_mode(node.surface_mode);
    let sw, sh = loon::surface_size_for(inner_box, smode);
    guard loon::surface_begin(g_vis_surface, max(1, sw), max(1, sh)) else { return; }

    var used_pm = false;
    if g_pm_bridge.available {
        let p_path = kometa_ipc::ipc_text(entry.path[..], entry.path_len);
        if pm_bridge_try_render(g_pm_bridge, slot_idx, p_path, m.vis, g_vis_surface) {
            if !slot.loaded || slot.milk_idx != (midx as! i16) {
                g_milk_pool.load_count += 1;
                slot.milk_idx = midx as! i16;
                slot.has_hlsl = entry.has_hlsl;
                slot.loaded = true;
                slot.faulted = false;
                slot.fault_len = 0;
            }
            slot.pm_active = true;
            used_pm = true;
        }
    }

    let title = milk_slot_title(entry, used_pm);
    let box = tui_vis_panel(frame, area, title[..], is_active, false);
    if used_pm {
        loon::render_surface(frame, box, g_vis_surface, smode);
        return;
    }
    if slot.pm_active {
        slot.pm_active = false;
        slot.loaded = false;
    }

    let ok_r = if slot_idx == 0 {
        milk_slot_step_and_render(slot, g_milk_state_0, g_milk_preset_0, g_milk_pool.load_count, entry, midx as! i16, m.vis, dt_ms, g_vis_surface)
    } else if slot_idx == 1 {
        milk_slot_step_and_render(slot, g_milk_state_1, g_milk_preset_1, g_milk_pool.load_count, entry, midx as! i16, m.vis, dt_ms, g_vis_surface)
    } else if slot_idx == 2 {
        milk_slot_step_and_render(slot, g_milk_state_2, g_milk_preset_2, g_milk_pool.load_count, entry, midx as! i16, m.vis, dt_ms, g_vis_surface)
    } else {
        milk_slot_step_and_render(slot, g_milk_state_3, g_milk_preset_3, g_milk_pool.load_count, entry, midx as! i16, m.vis, dt_ms, g_vis_surface)
    };
    if !ok_r {
        let err = if slot.fault_len > 0 { kometa_ipc::ipc_text(slot.fault_msg[..], slot.fault_len) } else { "fault" };
        let tx = box.x + max(0, (box.width - (err.len as i32) - 6) / 2);
        loon::text(frame, box, tx, box.y + box.height / 2, str("MILK: ", err), tui_clip_style());
        return;
    }
    loon::render_surface(frame, box, g_vis_surface, smode);
}
