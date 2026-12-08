// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Sandboxed `.wasm` visualizer plugin host (`kometa_vis_v1` ABI) backed by `gosling`.
// All arenas (`Module`, `JitModule`, `Instance`, `HostRouter`, `HostBindingTable`) are
// UI-thread-only owners and never placed inside `TuiModel` or shared with `tui_ws_worker`.
namespace kometa_tui;

import std;
import os;
import binary;
import loon from "../vendor/loon";
import kometa_dsp from "..";
import kometa_ipc from "../ipc";
import gosling from "github.com/anser-web/gosling@v0.1.0";

const VIS_PLUGIN_MAX_FILES:      i64 = 32;
const VIS_PLUGIN_MAX_ACTIVE:     i64 = 4;
const VIS_PLUGIN_FUEL_PER_FRAME: u64 = 2000000;
const VIS_PLUGIN_MAX_PAGES:      u32 = 64;
const VIS_PLUGIN_MAX_FUNCTIONS:  u32 = 1024;
const VIS_PLUGIN_MAX_CALL_DEPTH: i64 = 64;
const VIS_PLUGIN_MAX_WASM_BYTES: i64 = 8388608;
const VIS_PLUGIN_API_VERSION:    i32 = 1;
const VIS_PLUGIN_INPUT_MAGIC:    u32 = 0x31564D4B;
const VIS_PLUGIN_INPUT_VERSION:  u32 = 1;
const VIS_PLUGIN_INPUT_SIZE:     i64 = 1408;

const VIS_HOST_SINF:   u32 = 1;
const VIS_HOST_COSF:   u32 = 2;
const VIS_HOST_SQRTF:  u32 = 3;
const VIS_HOST_POWF:   u32 = 4;
const VIS_HOST_ATAN2F: u32 = 5;

struct WasmPluginEntry {
    path:     u8[256] = [0; 256],
    path_len: u16     = 0,
    name:     u8[48]  = [0; 48],
    name_len: u8      = 0,
    valid:    bool    = false,
}

struct WasmPluginRegistry {
    entries:      WasmPluginEntry[32] = [WasmPluginEntry { .. }; 32],
    count:        i64                 = 0,
    scanned:      bool                = false,
    last_dir:     u8[256]             = [0; 256],
    last_dir_len: u16                 = 0,
}

struct WasmSlotMeta {
    pane_id:       i64               = -1,
    plugin_idx:    i16               = -1,
    loaded:        bool              = false,
    faulted:       bool              = false,
    last_trap:     gosling::TrapCode = gosling::TrapCode.None,
    fault_msg:     u8[64]            = [0; 64],
    fault_len:     u8                = 0,
    display_name:  u8[48]            = [0; 48],
    display_len:   u8                = 0,
    input_ptr:     u32               = 0,
    fb_ptr:        u32               = 0,
    fb_w:          i32               = 0,
    fb_h:          i32               = 0,
    mem_pages:     u32               = 0,
    has_imports:   bool              = false,
    time_sec:      f32               = 0.0,
    last_tick:     u64               = 0,
    last_used_seq: u64               = 0,
    last_frame:    u64               = 0,
}

root struct WasmSlotPool {
    slots:        WasmSlotMeta[4]           = [WasmSlotMeta { .. }; 4],
    router:       gosling::HostRouter       = gosling::HostRouter { .. },
    b0:           gosling::HostBindingTable = gosling::HostBindingTable { .. },
    b1:           gosling::HostBindingTable = gosling::HostBindingTable { .. },
    b2:           gosling::HostBindingTable = gosling::HostBindingTable { .. },
    b3:           gosling::HostBindingTable = gosling::HostBindingTable { .. },
    router_ready: bool                      = false,
    use_seq:      u64                       = 0,
    frame_seq:    u64                       = 0,
    load_count:   u64                       = 0,
}
var g_wasm_reg:    WasmPluginRegistry = WasmPluginRegistry { .. };
var g_wasm_pool:   WasmSlotPool       = WasmSlotPool { .. };
var g_wasm_mod_0:  gosling::Module    = gosling::Module { .. };
var g_wasm_mod_1:  gosling::Module    = gosling::Module { .. };
var g_wasm_mod_2:  gosling::Module    = gosling::Module { .. };
var g_wasm_mod_3:  gosling::Module    = gosling::Module { .. };
var g_wasm_jit_0:  gosling::JitModule = gosling::JitModule { .. };
var g_wasm_jit_1:  gosling::JitModule = gosling::JitModule { .. };
var g_wasm_jit_2:  gosling::JitModule = gosling::JitModule { .. };
var g_wasm_jit_3:  gosling::JitModule = gosling::JitModule { .. };
var g_wasm_inst_0: gosling::Instance  = gosling::Instance { .. };
var g_wasm_inst_1: gosling::Instance  = gosling::Instance { .. };
var g_wasm_inst_2: gosling::Instance  = gosling::Instance { .. };
var g_wasm_inst_3: gosling::Instance  = gosling::Instance { .. };

fn vis_plugin_entry_name(e: const WasmPluginEntry&) -> const u8[:] {
    return kometa_ipc::ipc_text(e.name[..], e.name_len);
}

fn vis_plugin_sandbox_limits() -> gosling::SandboxLimits {
    return gosling::SandboxLimits {
        max_memory_pages: VIS_PLUGIN_MAX_PAGES,
        max_functions:    VIS_PLUGIN_MAX_FUNCTIONS,
        max_call_depth:   VIS_PLUGIN_MAX_CALL_DEPTH,
        initial_fuel:     VIS_PLUGIN_FUEL_PER_FRAME,
        enable_fuel:      true,
        ..
    };
}

inline fn vis_host_wrap_tau(x_in: f64) -> f64 {
    guard kometa_dsp::dsp_is_finite(x_in) else { return 0.0; }
    if x_in >= 1e15 || x_in <= -1e15 { return 0.0; }
    if x_in >= -kometa_dsp::DSP_PI && x_in <= kometa_dsp::DSP_PI { return x_in; }
    let q = x_in / kometa_dsp::DSP_TAU;
    let qi = q as! i64;
    let qf = qi as f64;
    let fl = if qf > q { qf - 1.0 } else { qf };
    return x_in - fl * kometa_dsp::DSP_TAU;
}

fn vis_host_powf(x: f64, y: f64) -> f64 {
    guard kometa_dsp::dsp_is_finite(x) && kometa_dsp::dsp_is_finite(y) else { return 0.0; }
    if y == 0.0 || x == 1.0 { return 1.0; }
    if x == 0.0 { return 0.0; }
    if x < 0.0 {
        if y >= 4.5e15 || y <= -4.5e15 { return 0.0; }
        let yi = y as! i64;
        guard yi == y else { return 0.0; }
        let mag = kometa_dsp::dsp_exp2(y * kometa_dsp::dsp_log2(-x));
        return if (yi & 1) != 0 { -mag } else { mag };
    }
    return kometa_dsp::dsp_exp2(y * kometa_dsp::dsp_log2(x));
}

// Registers freestanding `kometa_dsp` math imports (`env.sinf/cosf/sqrtf/powf/atan2f`) on `router`.
fn vis_plugin_bind_host_math(router: gosling::HostRouter&) {
    gosling::host_router_reset(router);
    let p1: gosling::ValType[1] = [gosling::ValType.F32];
    let p2: gosling::ValType[2] = [gosling::ValType.F32, gosling::ValType.F32];
    let r1: gosling::ValType[1] = [gosling::ValType.F32];
    let _ = gosling::host_router_register_typed(router, "env", "sinf", VIS_HOST_SINF, p1[..], r1[..]);
    let _ = gosling::host_router_register_typed(router, "env", "cosf", VIS_HOST_COSF, p1[..], r1[..]);
    let _ = gosling::host_router_register_typed(router, "env", "sqrtf", VIS_HOST_SQRTF, p1[..], r1[..]);
    let _ = gosling::host_router_register_typed(router, "env", "powf", VIS_HOST_POWF, p2[..], r1[..]);
    let _ = gosling::host_router_register_typed(router, "env", "atan2f", VIS_HOST_ATAN2F, p2[..], r1[..]);
}

fn vis_plugin_dispatch_host(inst: gosling::Instance&, handler_id: u32, args_base: i64) -> gosling::TrapCode {
    if handler_id == VIS_HOST_SINF || handler_id == VIS_HOST_COSF || handler_id == VIS_HOST_SQRTF {
        let x, ok = gosling::host_arg_f32(inst, args_base, 0);
        guard ok else { return gosling::TrapCode.ValueStackExhausted; }
        let y: f32 = if handler_id == VIS_HOST_SINF {
            kometa_dsp::dsp_sin(vis_host_wrap_tau(x)) as f32
        } else if handler_id == VIS_HOST_COSF {
            kometa_dsp::dsp_cos(vis_host_wrap_tau(x)) as f32
        } else {
            kometa_dsp::dsp_sqrt(x) as f32
        };
        guard gosling::host_ret_f32(inst, args_base, y) else { return gosling::TrapCode.ValueStackExhausted; }
        return gosling::TrapCode.None;
    }
    if handler_id == VIS_HOST_POWF || handler_id == VIS_HOST_ATAN2F {
        let a, ok_a = gosling::host_arg_f32(inst, args_base, 0);
        let b, ok_b = gosling::host_arg_f32(inst, args_base, 1);
        guard ok_a && ok_b else { return gosling::TrapCode.ValueStackExhausted; }
        let res: f32 = if handler_id == VIS_HOST_POWF {
            vis_host_powf(a, b) as f32
        } else {
            kometa_dsp::biquad_atan2(a, b) as f32
        };
        guard gosling::host_ret_f32(inst, args_base, res) else { return gosling::TrapCode.ValueStackExhausted; }
        return gosling::TrapCode.None;
    }
    return gosling::TrapCode.HostTrap;
}
fn vis_plugin_check_export_sig(
    mod:         const gosling::Module&,
    name:        const u8[:],
    exp_params:  const gosling::ValType[:],
    exp_results: const gosling::ValType[:],
) -> bool {
    let exp, ok = gosling::find_export(mod, name);
    guard ok && exp.kind == gosling::ExternalKind.Function else { return false; }
    let tidx: i64 = if exp.index < mod.import_func_count {
        let ii: i64 = exp.index;
        guard ii >= 0 && ii < mod.import_funcs.len else { return false; }
        mod.import_funcs[ii].type_idx
    } else {
        let fi: i64 = exp.index - mod.import_func_count;
        guard fi >= 0 && fi < mod.funcs.len else { return false; }
        mod.funcs[fi].type_idx
    };
    guard tidx >= 0 && tidx < mod.types.len else { return false; }
    let ft = mod.types[tidx];
    guard ft.param_len == exp_params.len && ft.result_len == exp_results.len else { return false; }
    let ps: i64 = ft.param_start;
    let pe = ps + ft.param_len;
    let rs: i64 = ft.result_start;
    let re = rs + ft.result_len;
    guard ps >= 0 && pe <= mod.type_vals.len && rs >= 0 && re <= mod.type_vals.len else { return false; }
    return mod.type_vals[ps..pe] == exp_params && mod.type_vals[rs..re] == exp_results;
}

fn vis_plugin_validate_abi(mod: const gosling::Module&) -> bool {
    guard mod.memories.len >= 1 && mod.import_mem_cnt == 0 && mod.import_table_cnt == 0 else { return false; }
    let p0: gosling::ValType[1] = [gosling::ValType.I32];
    let p2: gosling::ValType[2] = [gosling::ValType.I32, gosling::ValType.I32];
    let p5: gosling::ValType[5] = [
        gosling::ValType.I32, gosling::ValType.I32, gosling::ValType.I32,
        gosling::ValType.I32, gosling::ValType.F32,
    ];
    let r1: gosling::ValType[1] = [gosling::ValType.I32];
    guard vis_plugin_check_export_sig(mod, "kometa_vis_api_version", p0[..0], r1[..]) else { return false; }
    guard vis_plugin_check_export_sig(mod, "kometa_vis_alloc_input", p0[..0], r1[..]) else { return false; }
    guard vis_plugin_check_export_sig(mod, "kometa_vis_init", p2[..], r1[..]) else { return false; }
    guard vis_plugin_check_export_sig(mod, "kometa_vis_resize", p2[..], r1[..]) else { return false; }
    guard vis_plugin_check_export_sig(mod, "kometa_vis_render", p5[..], r1[..]) else { return false; }
    let _, has_nm = gosling::find_export(mod, "kometa_vis_name");
    if has_nm {
        guard vis_plugin_check_export_sig(mod, "kometa_vis_name", p2[..], r1[..]) else { return false; }
    }
    return true;
}

fn vis_plugin_call_export(
    inst:        gosling::Instance&,
    mod:         const gosling::Module&,
    jit:         const gosling::JitModule&,
    bindings:    const gosling::HostBindingTable&,
    has_imports: bool,
    export_name: const u8[:],
    args:        const gosling::Val[:],
) -> gosling::Val[..8], gosling::TrapCode {
    gosling::set_fuel(inst, VIS_PLUGIN_FUEL_PER_FRAME);
    if !has_imports {
        if jit.ready { return gosling::jit_call(inst, mod, jit, export_name, args); }
        return gosling::call(inst, mod, export_name, args);
    }
    var empty: gosling::Val[..8] = [];
    var exec = gosling::ExecState { .. };
    let ft, tr_b = gosling::begin_export_call(inst, mod, export_name, args, exec);
    guard tr_b == gosling::TrapCode.None else { return empty, tr_b; }
    while true {
        let ev = gosling::jit_step(inst, mod, jit, exec);
        match ev.kind {
            Done => { break; },
            Trap => { return empty, ev.trap; },
            OutOfFuel => { return empty, gosling::TrapCode.OutOfFuel; },
            HostCall => {
                let hid, ok_h = gosling::host_lookup_handler(bindings, ev.import_idx);
                guard ok_h else { return empty, gosling::TrapCode.HostTrap; }
                let tr_h = vis_plugin_dispatch_host(inst, hid, ev.args_base);
                guard tr_h == gosling::TrapCode.None else { return empty, tr_h; }
            },
            MemoryGrow => { gosling::complete_memory_grow_event(inst, ev); },
        }
    }
    return gosling::finish_export_call(inst, mod, ft, 0);
}
fn vis_plugin_read_guest_name(
    inst:        gosling::Instance&,
    mod:         const gosling::Module&,
    jit:         const gosling::JitModule&,
    bindings:    const gosling::HostBindingTable&,
    has_imports: bool,
    scratch_ptr: u32,
    out_buf:     u8[:],
    out_len:     u8&,
) {
    let exp, ok_exp = gosling::find_export(mod, "kometa_vis_name");
    guard ok_exp && exp.kind == gosling::ExternalKind.Function && scratch_ptr != 0 else { return; }
    let cap_i = min(out_buf.len, 48) as! i32;
    let args: gosling::Val[2] = [gosling::val_u32(scratch_ptr), gosling::val_i32(cap_i)];
    let res, tr = vis_plugin_call_export(inst, mod, jit, bindings, has_imports, "kometa_vis_name", args[..]);
    guard tr == gosling::TrapCode.None && res.len > 0 else { return; }
    let n = clamp(gosling::as_i32(res[0]) as i64, 0, out_buf.len);
    guard n > 0 else { return; }
    let sl, ok_m = gosling::get_memory_slice(inst, scratch_ptr, n as! u32);
    guard ok_m else { return; }
    var actual = sl.len;
    while actual > 0 && sl[actual - 1] == 0 { actual -= 1; }
    if actual > 0 { kometa_ipc::ipc_set_text8(out_buf, out_len, sl[..actual]); }
}

fn vis_plugin_probe_file(
    path:     const u8[:],
    stem:     const u8[:],
    router:   const gosling::HostRouter&,
    mod:      gosling::Module&,
    inst:     gosling::Instance&,
    bindings: gosling::HostBindingTable&,
    out_buf:  u8[:],
    out_len:  u8&,
) -> bool {
    var raw: u8[>..] = [];
    guard read_file(path, raw) && raw.len > 0 && raw.len <= VIS_PLUGIN_MAX_WASM_BYTES else { return false; }
    let limits = vis_plugin_sandbox_limits();
    guard gosling::parse_module(mod, raw[..], limits) == gosling::WasmError.Ok else { return false; }
    guard vis_plugin_validate_abi(mod) else { return false; }
    let _, all_bound = gosling::bind_module_imports(router, mod, bindings);
    guard all_bound else { return false; }
    guard gosling::instantiate(inst, mod, limits) == gosling::TrapCode.None else { return false; }

    let empty_jit = gosling::JitModule { .. };
    let empty_args: gosling::Val[..1] = [];
    let has_imp = mod.import_funcs.len > 0;
    let ver_res, ver_tr = vis_plugin_call_export(inst, mod, empty_jit, bindings, has_imp, "kometa_vis_api_version", empty_args[..]);
    guard ver_tr == gosling::TrapCode.None && ver_res.len > 0 else { return false; }
    guard gosling::as_i32(ver_res[0]) == VIS_PLUGIN_API_VERSION else { return false; }

    kometa_ipc::ipc_set_text8(out_buf, out_len, stem);
    let in_res, in_tr = vis_plugin_call_export(inst, mod, empty_jit, bindings, has_imp, "kometa_vis_alloc_input", empty_args[..]);
    if in_tr == gosling::TrapCode.None && in_res.len > 0 {
        let in_ptr = gosling::as_u32(in_res[0]);
        vis_plugin_read_guest_name(inst, mod, empty_jit, bindings, has_imp, in_ptr, out_buf, out_len);
    }
    return true;
}
fn vis_plugin_str_gt(a: const u8[:], b: const u8[:]) -> bool {
    let n = min(a.len, b.len);
    for i in n {
        if a[i] != b[i] { return a[i] > b[i]; }
    }
    return a.len > b.len;
}

// Scans `plugins_dir` for valid `kometa_vis_v1` `.wasm` files (sorted, max 32).
//
// Example:
//   let count = vis_plugin_scan_dir(g_wasm_reg, "/data/plugins");
fn vis_plugin_scan_dir(reg: WasmPluginRegistry&, plugins_dir: const u8[:]) -> i64 {
    reg.count = 0;
    reg.scanned = true;
    kometa_ipc::ipc_set_text16(reg.last_dir[..], reg.last_dir_len, plugins_dir);
    guard plugins_dir.len > 0 && is_dir(plugins_dir) else { return 0; }
    var names: u8[>..] = [];
    guard list_dir(plugins_dir, names) else { return 0; }

    var f_starts: i64[64] = [0; 64];
    var f_ends:   i64[64] = [0; 64];
    var f_cnt:    i64     = 0;
    var start:    i64     = 0;
    for end in (names.len + 1) {
        if end < names.len && names[end] != '\n' { continue; }
        var actual_end = end;
        if actual_end > start && names[actual_end - 1] == '\r' { actual_end -= 1; }
        let nm = names[start..actual_end];
        if nm.len > 5 && nm[(nm.len - 5)..] == ".wasm" && f_cnt < 64 {
            f_starts[f_cnt] = start;
            f_ends[f_cnt] = actual_end;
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

    var router = gosling::HostRouter { .. };
    vis_plugin_bind_host_math(router);
    var mod = gosling::Module { .. };
    var inst = gosling::Instance { .. };
    var bindings = gosling::HostBindingTable { .. };
    for i in f_cnt {
        if reg.count >= VIS_PLUGIN_MAX_FILES { break; }
        let nm = names[f_starts[i]..f_ends[i]];
        let full = str(plugins_dir, "/", nm);
        guard full.len <= 256 && file_exists(full[..]) else { continue; }
        let stem = nm[..(nm.len - 5)];
        var entry = WasmPluginEntry { .. };
        if vis_plugin_probe_file(full[..], stem, router, mod, inst, bindings, entry.name[..], entry.name_len) {
            kometa_ipc::ipc_set_text16(entry.path[..], entry.path_len, full[..]);
            entry.valid = true;
            reg.entries[reg.count] = entry;
            reg.count += 1;
        }
    }
    return reg.count;
}

inline fn vis_plugin_pack_px_rgba(px: loon::Pixel) -> u32 {
    return px.red | ((px.green as u32) << 8) | ((px.blue as u32) << 16) | ((px.alpha as u32) << 24);
}

inline fn vis_plugin_finite_f32(v: f32, fallback: f32) -> f32 {
    return if kometa_dsp::dsp_is_finite_f32(v) { v } else { fallback };
}

checkfree inline fn vis_put_u32le(dst: u8[:], off: i64, v: u32) {
    guard off >= 0 && off <= dst.len - 4 else { return; }
    dst[off] = (v & 0xFF) as u8;
    dst[off + 1] = ((v >> 8) & 0xFF) as u8;
    dst[off + 2] = ((v >> 16) & 0xFF) as u8;
    dst[off + 3] = ((v >> 24) & 0xFF) as u8;
}

checkfree inline fn vis_put_f32le(dst: u8[:], off: i64, v: f32) {
    vis_put_u32le(dst, off, binary::bits_of_f32(v));
}

// Serializes `vis` and active theme into a 1,408-byte little-endian `VisPluginInput` slice.
//
// Example:
//   var buf: u8[1408] = [0; 1408];
//   vis_plugin_pack_input(m.vis, true, 1.0, 16.0, chrome, pal, buf[..]);
fn vis_plugin_pack_input(
    vis:      const kometa_ipc::DaemonVisPacket&,
    playing:  bool,
    time_sec: f32,
    dt_ms:    f32,
    chrome:   const ChromeTheme&,
    pal:      const VisPalette&,
    out:      u8[:],
) {
    guard out.len >= VIS_PLUGIN_INPUT_SIZE else { return; }
    let bc = clamp(vis.band_count as i64, 0, 64) as! u32;
    let sc = clamp(vis.scope_len as i64, 0, 64) as! u32;
    vis_put_u32le(out, 0, VIS_PLUGIN_INPUT_MAGIC);
    vis_put_u32le(out, 4, VIS_PLUGIN_INPUT_VERSION);
    vis_put_f32le(out, 8, vis_plugin_finite_f32(time_sec, 0.0));
    vis_put_f32le(out, 12, vis_plugin_finite_f32(dt_ms, 0.0));
    vis_put_u32le(out, 16, if playing { 1 } else { 0 });
    vis_put_u32le(out, 20, bc);
    vis_put_u32le(out, 24, sc);
    vis_put_u32le(out, 28, 0);

    var has_lr = false;
    for i in 64 {
        if vis.levels_l_q[i] != 0 || vis.levels_r_q[i] != 0 {
            has_lr = true;
            break;
        }
    }
    for i in 64 {
        let ql = if has_lr { vis.levels_l_q[i] } else { vis.levels_q[i] };
        let qr = if has_lr { vis.levels_r_q[i] } else { vis.levels_q[i] };
        vis_put_f32le(out, 32 + i * 4, (ql / 255.0) as f32);
        vis_put_f32le(out, 288 + i * 4, (qr / 255.0) as f32);
        vis_put_f32le(out, 544 + i * 4, (vis.peaks_q[i] / 255.0) as f32);
        vis_put_f32le(out, 800 + i * 4, clamp((vis.scope_q[i] as f32) / 127.0, -1.0, 1.0));
        vis_put_f32le(out, 1056 + i * 4, clamp((vis.scope_r_q[i] as f32) / 127.0, -1.0, 1.0));
    }

    vis_put_f32le(out, 1312, vis_plugin_finite_f32(vis.l_rms_db, -120.0));
    vis_put_f32le(out, 1316, vis_plugin_finite_f32(vis.r_rms_db, -120.0));
    vis_put_f32le(out, 1320, vis_plugin_finite_f32(vis.lufs_s_db, -120.0));
    vis_put_f32le(out, 1324, clamp(vis_plugin_finite_f32(vis.correlation, 0.0), -1.0, 1.0));
    vis_put_f32le(out, 1328, clamp(vis_plugin_finite_f32(vis.balance, 0.0), -1.0, 1.0));
    vis_put_f32le(out, 1332, (vis.bass_energy / 255.0) as f32);
    vis_put_f32le(out, 1336, (vis.mid_energy / 255.0) as f32);
    vis_put_f32le(out, 1340, (vis.high_energy / 255.0) as f32);
    vis_put_f32le(out, 1344, (vis.beat_pulse / 255.0) as f32);
    for i in 6 { vis_put_f32le(out, 1348 + i * 4, 0.0); }

    let bg_px = tui_theme_surface_bg(chrome);
    vis_put_u32le(out, 1372, vis_plugin_pack_px_rgba(bg_px));
    for i in 6 {
        let px = tui_theme_sample(pal, (i * 1.0) / 5.0, pal.color_mode);
        vis_put_u32le(out, 1376 + i * 4, vis_plugin_pack_px_rgba(px));
    }
    vis_put_u32le(out, 1400, vis_plugin_pack_px_rgba(loon::pixel(pal.peak_rgb)));
    vis_put_u32le(out, 1404, vis_plugin_pack_px_rgba(loon::pixel(pal.trail_rgb)));
}

fn vis_plugin_set_fault(slot: WasmSlotMeta&, msg: const u8[:]) {
    slot.faulted = true;
    slot.loaded = false;
    kometa_ipc::ipc_set_text8(slot.fault_msg[..], slot.fault_len, msg);
}

fn vis_plugin_set_trap(slot: WasmSlotMeta&, tr: gosling::TrapCode) {
    slot.last_trap = tr;
    let msg = if tr == gosling::TrapCode.OutOfFuel {
        "OutOfFuel"
    } else {
        gosling::trap_code_name(tr)
    };
    vis_plugin_set_fault(slot, msg);
}

fn vis_plugin_free_slot(pool: WasmSlotPool&, slot_idx: i64) {
    guard slot_idx >= 0 && slot_idx < VIS_PLUGIN_MAX_ACTIVE else { return; }
    pool.slots[slot_idx] = WasmSlotMeta { .. };
    if slot_idx == 0 {
        gosling::jit_free(g_wasm_jit_0);
        g_wasm_mod_0.validated = false;
        g_wasm_inst_0.is_instantiated = false;
        pool.b0.handler_ids.clear();
    } else if slot_idx == 1 {
        gosling::jit_free(g_wasm_jit_1);
        g_wasm_mod_1.validated = false;
        g_wasm_inst_1.is_instantiated = false;
        pool.b1.handler_ids.clear();
    } else if slot_idx == 2 {
        gosling::jit_free(g_wasm_jit_2);
        g_wasm_mod_2.validated = false;
        g_wasm_inst_2.is_instantiated = false;
        pool.b2.handler_ids.clear();
    } else {
        gosling::jit_free(g_wasm_jit_3);
        g_wasm_mod_3.validated = false;
        g_wasm_inst_3.is_instantiated = false;
        pool.b3.handler_ids.clear();
    }
}
fn vis_plugin_free_all(pool: WasmSlotPool&) {
    for i in VIS_PLUGIN_MAX_ACTIVE {
        vis_plugin_free_slot(pool, i);
    }
    gosling::host_router_reset(pool.router);
    pool.router_ready = false;
    pool.use_seq = 0;
    pool.frame_seq = 0;
    pool.load_count = 0;
}

// Advances the frame stamp and pre-marks slots owned by currently visible `WasmPlugin` leaves
// so earlier leaves cannot cascade-evict higher-index active leaves within the same frame.
fn vis_plugin_begin_frame(pool: WasmSlotPool&, layout: const VisLayoutState&) {
    pool.frame_seq += 1;
    let cur_frame = pool.frame_seq;
    for i in VIS_MAX_NODES {
        if layout.nodes[i].kind != VisNodeKind.Leaf { continue; }
        if layout.nodes[i].widget != VisWidgetKind.WasmPlugin { continue; }
        let r = layout.leaf_rects[i];
        if r.width <= 0 || r.height <= 0 { continue; }
        if layout.solo_zoom && (i as! i8) != layout.active_leaf { continue; }
        for k in VIS_PLUGIN_MAX_ACTIVE {
            let s .= pool.slots[k];
            if s.pane_id == i && (s.loaded || s.faulted) {
                s.last_frame = cur_frame;
            }
        }
    }
}

fn vis_plugin_acquire_slot(pool: WasmSlotPool&, pane_id: i64, plugin_idx: i16) -> i64, bool {
    pool.use_seq += 1;
    let cur_seq = pool.use_seq;
    let cur_frame = pool.frame_seq;

    for i in VIS_PLUGIN_MAX_ACTIVE {
        let s .= pool.slots[i];
        if s.pane_id == pane_id && s.plugin_idx == plugin_idx {
            s.last_used_seq = cur_seq;
            s.last_frame = cur_frame;
            return i, true;
        }
    }
    for i in VIS_PLUGIN_MAX_ACTIVE {
        let s .= pool.slots[i];
        if s.pane_id == pane_id {
            s.last_used_seq = cur_seq;
            s.last_frame = cur_frame;
            return i, true;
        }
    }
    for i in VIS_PLUGIN_MAX_ACTIVE {
        let s .= pool.slots[i];
        if !s.loaded && !s.faulted && s.plugin_idx < 0 {
            s.pane_id = pane_id;
            s.last_used_seq = cur_seq;
            s.last_frame = cur_frame;
            return i, true;
        }
    }
    var lru:      i64 = -1;
    var best_seq: u64 = 0xFFFFFFFFFFFFFFFF;
    for i in VIS_PLUGIN_MAX_ACTIVE {
        let s .= pool.slots[i];
        if cur_frame > 0 && s.last_frame == cur_frame { continue; }
        if s.last_used_seq < best_seq {
            best_seq = s.last_used_seq;
            lru = i;
        }
    }
    guard lru >= 0 else { return -1, false; }
    vis_plugin_free_slot(pool, lru);
    pool.slots[lru].pane_id = pane_id;
    pool.slots[lru].last_used_seq = cur_seq;
    pool.slots[lru].last_frame = cur_frame;
    return lru, true;
}
fn vis_plugin_load_arenas(
    slot:       WasmSlotMeta&,
    router:     gosling::HostRouter&,
    mod:        gosling::Module&,
    jit:        gosling::JitModule&,
    inst:       gosling::Instance&,
    bindings:   gosling::HostBindingTable&,
    reg:        const WasmPluginRegistry&,
    plugin_idx: i16,
) -> bool {
    guard plugin_idx >= 0 && plugin_idx < reg.count else { return false; }
    let entry .= reg.entries[plugin_idx];
    kometa_ipc::ipc_set_text8(slot.display_name[..], slot.display_len, vis_plugin_entry_name(entry));
    let path = kometa_ipc::ipc_text(entry.path[..], entry.path_len);
    var raw: u8[>..] = [];
    guard read_file(path, raw) && raw.len > 0 && raw.len <= VIS_PLUGIN_MAX_WASM_BYTES else {
        vis_plugin_set_fault(slot, "read failed");
        return false;
    }

    let limits = vis_plugin_sandbox_limits();
    let perr = gosling::parse_module(mod, raw[..], limits);
    guard perr == gosling::WasmError.Ok else {
        vis_plugin_set_fault(slot, gosling::wasm_error_name(perr));
        return false;
    }
    guard vis_plugin_validate_abi(mod) else {
        vis_plugin_set_fault(slot, "invalid kometa_vis_v1 ABI");
        return false;
    }
    let _, all_bound = gosling::bind_module_imports(router, mod, bindings);
    guard all_bound else {
        vis_plugin_set_fault(slot, "unbound host imports");
        return false;
    }
    slot.has_imports = mod.import_funcs.len > 0;

    let tr_i = gosling::instantiate(inst, mod, limits);
    guard tr_i == gosling::TrapCode.None else {
        vis_plugin_set_trap(slot, tr_i);
        return false;
    }
    slot.mem_pages = inst.mem.pages;
    let _ = gosling::jit_compile_module(jit, mod);

    let empty_args: gosling::Val[..1] = [];
    let vres, vtr = vis_plugin_call_export(
        inst, mod, jit, bindings, slot.has_imports, "kometa_vis_api_version", empty_args[..],
    );
    guard vtr == gosling::TrapCode.None else {
        vis_plugin_set_trap(slot, vtr);
        return false;
    }
    guard vres.len > 0 && gosling::as_i32(vres[0]) == VIS_PLUGIN_API_VERSION else {
        vis_plugin_set_fault(slot, "unsupported API version");
        return false;
    }

    let ires, itr = vis_plugin_call_export(
        inst, mod, jit, bindings, slot.has_imports, "kometa_vis_alloc_input", empty_args[..],
    );
    guard itr == gosling::TrapCode.None else {
        vis_plugin_set_trap(slot, itr);
        return false;
    }
    let in_ptr = if ires.len > 0 { gosling::as_u32(ires[0]) } else { 0 };
    let _, ok_in = gosling::get_memory_slice(inst, in_ptr, VIS_PLUGIN_INPUT_SIZE as! u32);
    guard in_ptr != 0 && ok_in else {
        vis_plugin_set_fault(slot, "alloc_input OOB");
        return false;
    }
    slot.input_ptr = in_ptr;
    vis_plugin_read_guest_name(
        inst, mod, jit, bindings, slot.has_imports, in_ptr, slot.display_name[..], slot.display_len,
    );
    slot.mem_pages = inst.mem.pages;
    slot.loaded = true;
    slot.faulted = false;
    slot.fault_len = 0;
    return true;
}
fn vis_plugin_render_arenas(
    slot:       WasmSlotMeta&,
    load_count: u64&,
    router:     gosling::HostRouter&,
    mod:        gosling::Module&,
    jit:        gosling::JitModule&,
    inst:       gosling::Instance&,
    bindings:   gosling::HostBindingTable&,
    reg:        const WasmPluginRegistry&,
    plugin_idx: i16,
    w:          i32,
    h:          i32,
    dt_ms:      f32,
    time_sec:   f32,
    vis:        const kometa_ipc::DaemonVisPacket&,
    playing:    bool,
    chrome:     const ChromeTheme&,
    pal:        const VisPalette&,
    out_surf:   loon::Surface&,
) -> bool {
    if slot.faulted && slot.plugin_idx == plugin_idx {
        return false;
    }
    if !slot.loaded || slot.plugin_idx != plugin_idx {
        slot.plugin_idx = plugin_idx;
        slot.fb_ptr = 0;
        slot.fb_w = 0;
        slot.fb_h = 0;
        load_count += 1;
        guard vis_plugin_load_arenas(slot, router, mod, jit, inst, bindings, reg, plugin_idx) else { return false; }
    }

    if slot.fb_ptr == 0 || slot.fb_w != w || slot.fb_h != h {
        let fn_name = if slot.fb_ptr == 0 { "kometa_vis_init" } else { "kometa_vis_resize" };
        let sz_args: gosling::Val[2] = [gosling::val_i32(w), gosling::val_i32(h)];
        let fbres, fbtr = vis_plugin_call_export(
            inst, mod, jit, bindings, slot.has_imports, fn_name, sz_args[..],
        );
        slot.mem_pages = inst.mem.pages;
        guard fbtr == gosling::TrapCode.None else {
            vis_plugin_set_trap(slot, fbtr);
            return false;
        }
        let next_fb = if fbres.len > 0 { gosling::as_u32(fbres[0]) } else { 0 };
        guard next_fb != 0 else {
            vis_plugin_set_fault(slot, "fb alloc failed");
            return false;
        }
        slot.fb_ptr = next_fb;
        slot.fb_w = w;
        slot.fb_h = h;
    }

    var in_buf: u8[1408] = [0; 1408];
    vis_plugin_pack_input(vis, playing, time_sec, dt_ms, chrome, pal, in_buf[..]);
    guard gosling::guest_write_bytes(inst, slot.input_ptr, in_buf[..]) else {
        vis_plugin_set_fault(slot, "input write OOB");
        return false;
    }

    let r_args: gosling::Val[5] = [
        gosling::val_u32(slot.input_ptr),
        gosling::val_u32(slot.fb_ptr),
        gosling::val_i32(w),
        gosling::val_i32(h),
        gosling::val_f32(dt_ms),
    ];
    let rres, rtr = vis_plugin_call_export(
        inst, mod, jit, bindings, slot.has_imports, "kometa_vis_render", r_args[..],
    );
    slot.mem_pages = inst.mem.pages;
    guard rtr == gosling::TrapCode.None else {
        vis_plugin_set_trap(slot, rtr);
        return false;
    }
    guard rres.len > 0 && gosling::as_i32(rres[0]) == 0 else {
        vis_plugin_set_fault(slot, "render failed");
        return false;
    }

    let fb_bytes = ((w as i64) * h * 4) as! u32;
    let fb_sl, ok_fb = gosling::get_memory_slice(inst, slot.fb_ptr, fb_bytes);
    guard ok_fb else {
        vis_plugin_set_fault(slot, "framebuffer OOB");
        return false;
    }
    guard loon::surface_begin(out_surf, w, h) else {
        vis_plugin_set_fault(slot, "surface alloc failed");
        return false;
    }
    let total_px = (w as i64) * h;
    for i in total_px {
        let off = i * 4;
        out_surf.pixels[i] = loon::Pixel {
            red:   fb_sl[off],
            green: fb_sl[off + 1],
            blue:  fb_sl[off + 2],
            alpha: fb_sl[off + 3],
        };
    }
    return true;
}
// Renders one `kometa_vis_v1` frame into `out_surf` under fuel and memory sandboxing.
//
// Example:
//   let ok = vis_plugin_render_slot(g_wasm_pool, g_wasm_reg, 0, 0, 64, 32, 16.0, 0.5, m.vis, true, chrome, pal, g_vis_surface);
fn vis_plugin_render_slot(
    pool:       WasmSlotPool&,
    reg:        const WasmPluginRegistry&,
    slot_idx:   i64,
    plugin_idx: i16,
    w:          i32,
    h:          i32,
    dt_ms:      f32,
    time_sec:   f32,
    vis:        const kometa_ipc::DaemonVisPacket&,
    playing:    bool,
    chrome:     const ChromeTheme&,
    pal:        const VisPalette&,
    out_surf:   loon::Surface&,
) -> bool {
    guard slot_idx >= 0 && slot_idx < VIS_PLUGIN_MAX_ACTIVE else { return false; }
    guard w >= 1 && h >= 1 && (w as i64) * h <= loon::MAX_SURFACE_PIXELS else { return false; }
    guard (w as i64) * h * 4 <= 0x7FFFFFFF else { return false; }

    if !pool.router_ready {
        vis_plugin_bind_host_math(pool.router);
        pool.router_ready = true;
    }
    if slot_idx == 0 {
        return vis_plugin_render_arenas(
            pool.slots[0], pool.load_count, pool.router, g_wasm_mod_0, g_wasm_jit_0, g_wasm_inst_0, pool.b0,
            reg, plugin_idx, w, h, dt_ms, time_sec, vis, playing, chrome, pal, out_surf,
        );
    }
    if slot_idx == 1 {
        return vis_plugin_render_arenas(
            pool.slots[1], pool.load_count, pool.router, g_wasm_mod_1, g_wasm_jit_1, g_wasm_inst_1, pool.b1,
            reg, plugin_idx, w, h, dt_ms, time_sec, vis, playing, chrome, pal, out_surf,
        );
    }
    if slot_idx == 2 {
        return vis_plugin_render_arenas(
            pool.slots[2], pool.load_count, pool.router, g_wasm_mod_2, g_wasm_jit_2, g_wasm_inst_2, pool.b2,
            reg, plugin_idx, w, h, dt_ms, time_sec, vis, playing, chrome, pal, out_surf,
        );
    }
    return vis_plugin_render_arenas(
        pool.slots[3], pool.load_count, pool.router, g_wasm_mod_3, g_wasm_jit_3, g_wasm_inst_3, pool.b3,
        reg, plugin_idx, w, h, dt_ms, time_sec, vis, playing, chrome, pal, out_surf,
    );
}
