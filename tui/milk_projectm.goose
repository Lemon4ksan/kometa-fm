// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Optional dynamic `libprojectM-4` offscreen GL bridge for MilkDrop 2 HLSL presets.
// All `ProjectMBridge` handles and scratch buffers are UI-thread-only.
namespace kometa_tui;

import std;
import loon from "nicodes/loon@v0.7.1";
import kometa_ipc from "../ipc";

extern fn native_pm_probe(search_dir: const u8[:]) -> i32 = "kometa_pm_bridge_probe";
extern fn native_pm_create(w: i32, h: i32) -> u64 = "kometa_pm_bridge_create";
extern fn native_pm_destroy(handle: u64) = "kometa_pm_bridge_destroy";
extern fn native_pm_load_preset(handle: u64, path: const u8[:]) -> i32 = "kometa_pm_bridge_load_preset";
extern fn native_pm_feed_pcm_i16(handle: u64, interleaved_lr: const i16[:]) -> i32 = "kometa_pm_bridge_feed_pcm_i16";
extern fn native_pm_render_rgba(handle: u64, w: i32, h: i32, out_rgba: u8[:]) -> i32 = "kometa_pm_bridge_render_rgba";
extern fn native_pm_shutdown() = "kometa_pm_bridge_shutdown";

struct PmSlotState {
    handle:   u64     = 0,
    path:     u8[256] = [0; 256],
    path_len: u16     = 0,
    faulted:  bool    = false,
}

root struct ProjectMBridge {
    probed:       bool           = false,
    available:    bool           = false,
    handle:       u64            = 0,
    slots:        PmSlotState[4] = [PmSlotState { .. }; 4],
    rgba_scratch: u8[>..]        = [],
}

var g_pm_bridge: ProjectMBridge = ProjectMBridge { .. };

fn pm_bridge_sync_handle(bridge: ProjectMBridge&) {
    bridge.handle = 0;
    for i in MILK_MAX_ACTIVE {
        if bridge.slots[i].handle != 0 {
            bridge.handle = bridge.slots[i].handle;
            return;
        }
    }
}

fn pm_bridge_release_slot(bridge: ProjectMBridge&, slot_id: i64) {
    guard slot_id >= 0 && slot_id < MILK_MAX_ACTIVE else { return; }
    let h = bridge.slots[slot_id].handle;
    if h != 0 {
        native_pm_destroy(h);
    }
    bridge.slots[slot_id] = PmSlotState { .. };
    pm_bridge_sync_handle(bridge);
}

// Destroys all active `libprojectM-4` slot handles and tears down offscreen GL state.
fn pm_bridge_shutdown(bridge: ProjectMBridge&) {
    var orphan_h = bridge.handle;
    for i in MILK_MAX_ACTIVE {
        let sh = bridge.slots[i].handle;
        if sh != 0 {
            if sh == orphan_h { orphan_h = 0; }
            native_pm_destroy(sh);
        }
        bridge.slots[i] = PmSlotState { .. };
    }
    if orphan_h != 0 {
        native_pm_destroy(orphan_h);
    }
    native_pm_shutdown();
    bridge.rgba_scratch.clear();
    bridge.handle = 0;
    bridge.available = false;
    bridge.probed = false;
}

// Probes `search_dir` (or OS library paths when empty) for `libprojectM-4` and an offscreen GL context.
fn pm_bridge_probe(search_dir: const u8[:]) -> bool {
    for i in MILK_MAX_ACTIVE { pm_bridge_release_slot(g_pm_bridge, i); }
    let ok = native_pm_probe(search_dir) != 0;
    g_pm_bridge.probed = true;
    g_pm_bridge.available = ok;
    g_pm_bridge.handle = 0;
    return ok;
}

fn pm_bridge_dirname(path: const u8[:]) -> const u8[:] {
    var last: i64 = -1;
    for b, i in path {
        if b == '/' || b == '\\' { last = i; }
    }
    if last <= 0 { return ""; }
    return path[..last];
}

// Probes `<data_dir>/bin`, executable directory, and OS default search paths in order.
fn pm_bridge_init(data_dir: const u8[:], exe_path: const u8[:] = "") -> bool {
    if data_dir.len > 0 {
        let sep = if data_dir[data_dir.len - 1] == '/' || data_dir[data_dir.len - 1] == '\\' { "" } else { "/" };
        let bin_dir = str(data_dir, sep, "bin");
        if pm_bridge_probe(bin_dir[..]) { return true; }
    }
    if exe_path.len > 0 {
        let ed = pm_bridge_dirname(exe_path);
        if ed.len > 0 && pm_bridge_probe(ed) { return true; }
    }
    return pm_bridge_probe("");
}

// Interleaves quantized `pcm_l_q`/`pcm_r_q` stereo frames into `out_lr` (`[L, R, ...]`), clamping to 512 frames.
fn pm_bridge_interleave_pcm(vis: const kometa_ipc::DaemonVisPacket&, out_lr: i16[:]) -> i64 {
    let max_f = min(512, out_lr.len / 2);
    let n = clamp(vis.pcm_len as i64, 0, max_f);
    for i in n {
        out_lr[i * 2] = vis.pcm_l_q[i];
        out_lr[i * 2 + 1] = vis.pcm_r_q[i];
    }
    return n;
}

// Feeds clamped stereo `i16` PCM samples from `vis` into a `projectM` bridge handle.
fn pm_bridge_feed_pcm(handle: u64, vis: const kometa_ipc::DaemonVisPacket&) -> bool {
    guard handle != 0 else { return false; }
    var lr: i16[1024] = [0; 1024];
    let n = pm_bridge_interleave_pcm(vis, lr[..]);
    if n <= 0 { return true; }
    return native_pm_feed_pcm_i16(handle, lr[..(n * 2)]) != 0;
}

// Renders `preset_path` at `surf.width x surf.height` via `libprojectM-4` when available.
fn pm_bridge_try_render(
    bridge:      ProjectMBridge&,
    slot_id:     i64,
    preset_path: const u8[:],
    vis:         const kometa_ipc::DaemonVisPacket&,
    surf:        loon::Surface&,
) -> bool {
    guard bridge.available && slot_id >= 0 && slot_id < MILK_MAX_ACTIVE else { return false; }
    guard preset_path.len > 0 && preset_path.len <= 256 else { return false; }
    let w = surf.width;
    let h = surf.height;
    guard w >= 1 && h >= 1 && (w as i64) * h <= loon::MAX_SURFACE_PIXELS else { return false; }
    let n_px = (w as i64) * h;
    let need = n_px * 4;
    guard surf.pixels.len >= n_px && need <= 0x7FFFFFFF else { return false; }

    let slot .= bridge.slots[slot_id];
    let same_path = kometa_ipc::ipc_text(slot.path[..], slot.path_len) == preset_path;
    if !same_path || slot.handle == 0 {
        slot.faulted = false;
        if slot.handle == 0 {
            let hdl = native_pm_create(w, h);
            guard hdl != 0 else {
                slot.faulted = true;
                return false;
            }
            slot.handle = hdl;
            pm_bridge_sync_handle(bridge);
        }
        kometa_ipc::ipc_set_text16(slot.path[..], slot.path_len, preset_path);
        if native_pm_load_preset(slot.handle, preset_path) == 0 {
            slot.faulted = true;
            return false;
        }
    }
    guard !slot.faulted else { return false; }
    guard pm_bridge_feed_pcm(slot.handle, vis) else { return false; }

    while bridge.rgba_scratch.len < need { bridge.rgba_scratch.push(0); }
    guard native_pm_render_rgba(slot.handle, w, h, bridge.rgba_scratch[..need]) != 0 else { return false; }
    for i in n_px {
        let off = i * 4;
        surf.pixels[i] = loon::Pixel {
            red:   bridge.rgba_scratch[off],
            green: bridge.rgba_scratch[off + 1],
            blue:  bridge.rgba_scratch[off + 2],
            alpha: bridge.rgba_scratch[off + 3],
        };
    }
    return true;
}
