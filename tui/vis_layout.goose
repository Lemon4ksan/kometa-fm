// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Flat POD BSP split-tree layout, presets, divider drag/double-click resize,
// keyboard navigation, and atomic JSON persistence (`tui_vis.json`) for Visualizer Deck.
namespace kometa_tui;

import std;
import os;
import json;
import loon from "nicodes/loon@v0.7.1";

const VIS_MAX_LEAVES:            i64 = 9;
const VIS_MAX_NODES:             i64 = 17;
const VIS_MAX_DIVIDERS:          i64 = 16;
const VIS_MIN_CELL_W:            i32 = 12;
const VIS_MIN_CELL_H:            i32 = 4;
const VIS_DEFAULT_RATIO_Q10:     u16 = 512;
const VIS_MIN_RATIO_Q10:         u16 = 100;
const VIS_MAX_RATIO_Q10:         u16 = 900;
const VIS_METER_RAIL_DEFAULT:    u16 = 22;
const VIS_METER_RAIL_MIN:        u16 = 16;
const VIS_METER_RAIL_MAX:        u16 = 36;
const VIS_DBLCLICK_TICKS:        u64 = 25;
const VIS_WIDGET_COUNT:          i64 = 17;
const VIS_PRESET_COUNT:          i64 = 8;
const VIS_Q_SPLIT_DEFAULT:       i32 = 54;
const VIS_Q_SPLIT_MIN:           i32 = 25;
const VIS_Q_SPLIT_MAX:           i32 = 75;
const VIS_Q_RIGHT_SPLIT_DEFAULT: i32 = 42;
const VIS_Q_RIGHT_SPLIT_MIN:     i32 = 20;
const VIS_Q_RIGHT_SPLIT_MAX:     i32 = 70;

enum VisLayoutPreset {
    Solo1x1,
    DualCol,
    DualRow,
    HeroTop,
    HeroBottom,
    Grid2x2,
    Grid3x2,
    Grid3x3,
}

enum VisWidgetKind {
    SpecBars,
    SpecStereo,
    SpecCurve,
    Waterfall,
    RadialSpec,
    OctaveBlocks,
    Oscilloscope,
    RollingWave,
    Goniometer,
    PhaseRadar,
    MetersTile,
    AnalogVu,
    LoudnessHist,
    ReactiveArt,
    TapeDeck,
    WasmPlugin,
    MilkDropSlot,
}

enum VisNodeKind {
    Empty,
    Split,
    Leaf,
}

struct VisSplitNode {
    kind:         VisNodeKind   = VisNodeKind.Empty,
    axis:         loon::Axis    = loon::Axis.Horizontal,
    ratio_q10:    u16           = 512,
    left:         i8            = -1,
    right:        i8            = -1,
    parent:       i8            = -1,
    widget:       VisWidgetKind = VisWidgetKind.SpecBars,
    plugin_idx:   i16           = 0,
    milk_idx:     i16           = 0,
    palette_ovr:  i16           = -1,
    surface_mode: u8            = 0,
    zoom_gain:    u8            = 0,
}

struct SplitDivider {
    node_idx: i8         = -1,
    axis:     loon::Axis = loon::Axis.Horizontal,
    rect:     loon::Rect = loon::Rect { .. },
}

struct VisLayoutState {
    preset:               VisLayoutPreset  = VisLayoutPreset.HeroTop,
    root_idx:             i8               = 0,
    active_leaf:          i8               = 0,
    solo_zoom:            bool             = false,
    show_meter_rail:      bool             = true,
    meter_rail_width:     u16              = 22,
    nodes:                VisSplitNode[17] = [VisSplitNode { .. }; 17],
    leaf_rects:           loon::Rect[17]   = [loon::Rect { .. }; 17],
    node_rects:           loon::Rect[17]   = [loon::Rect { .. }; 17],
    dividers:             SplitDivider[16] = [SplitDivider { .. }; 16],
    divider_count:        i64              = 0,
    drag_div_idx:         i64              = -1,
    drag_start_pos:       i32              = 0,
    drag_start_ratio:     u16              = 512,
    last_click_div:       i64              = -1,
    last_click_tick:      u64              = 0,
    last_area:            loon::Rect       = loon::Rect { .. },
    dirty_save:           bool             = false,
    save_dirty_tick:      u64              = 0,
    theme_name:           u8[32]           = [0; 32],
    theme_name_len:       u8               = 0,
    q_split_pct:          i32              = 54,
    q_right_split_pct:    i32              = 42,
    last_browser_dir:     u8[256]          = [0; 256],
    last_browser_dir_len: u16              = 0,
}

fn vis_widget_to_i64(w: VisWidgetKind) -> i64 {
    return match w {
        SpecBars => 0, SpecStereo => 1, SpecCurve => 2, Waterfall => 3,
        RadialSpec => 4, OctaveBlocks => 5, Oscilloscope => 6, RollingWave => 7,
        Goniometer => 8, PhaseRadar => 9, MetersTile => 10, AnalogVu => 11,
        LoudnessHist => 12, ReactiveArt => 13, TapeDeck => 14, WasmPlugin => 15,
        MilkDropSlot => 16,
    };
}

fn vis_widget_from_i64(v: i64) -> VisWidgetKind {
    let idx = ((v % VIS_WIDGET_COUNT) + VIS_WIDGET_COUNT) % VIS_WIDGET_COUNT;
    if idx == 0 { return VisWidgetKind.SpecBars; }
    if idx == 1 { return VisWidgetKind.SpecStereo; }
    if idx == 2 { return VisWidgetKind.SpecCurve; }
    if idx == 3 { return VisWidgetKind.Waterfall; }
    if idx == 4 { return VisWidgetKind.RadialSpec; }
    if idx == 5 { return VisWidgetKind.OctaveBlocks; }
    if idx == 6 { return VisWidgetKind.Oscilloscope; }
    if idx == 7 { return VisWidgetKind.RollingWave; }
    if idx == 8 { return VisWidgetKind.Goniometer; }
    if idx == 9 { return VisWidgetKind.PhaseRadar; }
    if idx == 10 { return VisWidgetKind.MetersTile; }
    if idx == 11 { return VisWidgetKind.AnalogVu; }
    if idx == 12 { return VisWidgetKind.LoudnessHist; }
    if idx == 13 { return VisWidgetKind.ReactiveArt; }
    if idx == 14 { return VisWidgetKind.TapeDeck; }
    if idx == 15 { return VisWidgetKind.WasmPlugin; }
    return VisWidgetKind.MilkDropSlot;
}

fn vis_widget_title(w: VisWidgetKind) -> const u8[:] {
    return match w {
        SpecBars => "Spectrum Analyzer",
        SpecStereo => "Stereo Spectrum",
        SpecCurve => "Spectrum Curve",
        Waterfall => "Spectrogram Waterfall",
        RadialSpec => "Radial Spectrum",
        OctaveBlocks => "1/3-Octave Blocks",
        Oscilloscope => "Triggered Oscilloscope",
        RollingWave => "Rolling Waveform",
        Goniometer => "Lissajous Goniometer",
        PhaseRadar => "Phase Radar",
        MetersTile => "Meters Tile",
        AnalogVu => "Analog VU",
        LoudnessHist => "LUFS History",
        ReactiveArt => "Reactive Art",
        TapeDeck => "Tape Deck",
        WasmPlugin => "WASM Plugin",
        MilkDropSlot => "MilkDrop Shader",
    };
}

fn vis_widget_has_zoom(w: VisWidgetKind) -> bool {
    return match w {
        SpecBars => true, SpecStereo => true, SpecCurve => true, Waterfall => true,
        RadialSpec => true, OctaveBlocks => true, Oscilloscope => true, RollingWave => true,
        Goniometer => true, PhaseRadar => true, ReactiveArt => true,
        MetersTile => false, AnalogVu => false, LoudnessHist => false,
        TapeDeck => false, WasmPlugin => false, MilkDropSlot => false,
    };
}

fn vis_preset_to_i64(p: VisLayoutPreset) -> i64 {
    return match p {
        Solo1x1 => 0, DualCol => 1, DualRow => 2, HeroTop => 3,
        HeroBottom => 4, Grid2x2 => 5, Grid3x2 => 6, Grid3x3 => 7,
    };
}

fn vis_preset_from_i64(v: i64) -> VisLayoutPreset {
    let idx = ((v % VIS_PRESET_COUNT) + VIS_PRESET_COUNT) % VIS_PRESET_COUNT;
    if idx == 0 { return VisLayoutPreset.Solo1x1; }
    if idx == 1 { return VisLayoutPreset.DualCol; }
    if idx == 2 { return VisLayoutPreset.DualRow; }
    if idx == 3 { return VisLayoutPreset.HeroTop; }
    if idx == 4 { return VisLayoutPreset.HeroBottom; }
    if idx == 5 { return VisLayoutPreset.Grid2x2; }
    if idx == 6 { return VisLayoutPreset.Grid3x2; }
    return VisLayoutPreset.Grid3x3;
}

fn vis_preset_name(p: VisLayoutPreset) -> const u8[:] {
    return match p {
        Solo1x1 => "Solo1x1", DualCol => "DualCol", DualRow => "DualRow", HeroTop => "HeroTop",
        HeroBottom => "HeroBottom", Grid2x2 => "Grid2x2", Grid3x2 => "Grid3x2", Grid3x3 => "Grid3x3",
    };
}

fn vis_set_split(st: VisLayoutState&, idx: i64, parent: i8, axis: loon::Axis, ratio: u16, left: i8, right: i8) {
    st.nodes[idx] = VisSplitNode {
        kind:      VisNodeKind.Split,
        axis:      axis,
        ratio_q10: ratio,
        left:      left,
        right:     right,
        parent:    parent,
        ..
    };
}

fn vis_set_leaf(st: VisLayoutState&, idx: i64, parent: i8, widget: VisWidgetKind) {
    st.nodes[idx] = VisSplitNode {
        kind:   VisNodeKind.Leaf,
        parent: parent,
        widget: widget,
        ..
    };
}

fn vis_reset_nodes(st: VisLayoutState&) {
    for i in VIS_MAX_NODES {
        st.nodes[i] = VisSplitNode { .. };
        st.leaf_rects[i] = loon::Rect { .. };
        st.node_rects[i] = loon::Rect { .. };
    }
    st.divider_count = 0;
    st.drag_div_idx = -1;
    st.last_click_div = -1;
}

fn vis_layout_apply_preset(st: VisLayoutState&, preset: VisLayoutPreset) {
    vis_reset_nodes(st);
    st.preset = preset;
    st.root_idx = 0;
    st.solo_zoom = false;
    match preset {
        Solo1x1 => {
            vis_set_leaf(st, 0, -1, VisWidgetKind.SpecBars);
            st.active_leaf = 0;
        },
        DualCol => {
            vis_set_split(st, 0, -1, loon::Axis.Horizontal, 512, 1, 2);
            vis_set_leaf(st, 1, 0, VisWidgetKind.SpecBars);
            vis_set_leaf(st, 2, 0, VisWidgetKind.Oscilloscope);
            st.active_leaf = 1;
        },
        DualRow => {
            vis_set_split(st, 0, -1, loon::Axis.Vertical, 512, 1, 2);
            vis_set_leaf(st, 1, 0, VisWidgetKind.SpecBars);
            vis_set_leaf(st, 2, 0, VisWidgetKind.Oscilloscope);
            st.active_leaf = 1;
        },
        HeroTop => {
            vis_set_split(st, 0, -1, loon::Axis.Vertical, 553, 1, 2);
            vis_set_leaf(st, 1, 0, VisWidgetKind.SpecBars);
            vis_set_split(st, 2, 0, loon::Axis.Horizontal, 614, 3, 4);
            vis_set_leaf(st, 3, 2, VisWidgetKind.Oscilloscope);
            vis_set_leaf(st, 4, 2, VisWidgetKind.Goniometer);
            st.active_leaf = 1;
        },
        HeroBottom => {
            vis_set_split(st, 0, -1, loon::Axis.Vertical, 470, 1, 2);
            vis_set_split(st, 1, 0, loon::Axis.Horizontal, 512, 3, 4);
            vis_set_leaf(st, 3, 1, VisWidgetKind.Oscilloscope);
            vis_set_leaf(st, 4, 1, VisWidgetKind.Goniometer);
            vis_set_leaf(st, 2, 0, VisWidgetKind.SpecBars);
            st.active_leaf = 2;
        },
        Grid2x2 => {
            vis_set_split(st, 0, -1, loon::Axis.Vertical, 512, 1, 2);
            vis_set_split(st, 1, 0, loon::Axis.Horizontal, 512, 3, 4);
            vis_set_leaf(st, 3, 1, VisWidgetKind.SpecBars);
            vis_set_leaf(st, 4, 1, VisWidgetKind.SpecStereo);
            vis_set_split(st, 2, 0, loon::Axis.Horizontal, 512, 5, 6);
            vis_set_leaf(st, 5, 2, VisWidgetKind.Oscilloscope);
            vis_set_leaf(st, 6, 2, VisWidgetKind.Goniometer);
            st.active_leaf = 3;
        },
        Grid3x2 => {
            vis_set_split(st, 0, -1, loon::Axis.Vertical, 512, 1, 2);
            vis_set_split(st, 1, 0, loon::Axis.Horizontal, 341, 3, 4);
            vis_set_leaf(st, 3, 1, VisWidgetKind.SpecBars);
            vis_set_split(st, 4, 1, loon::Axis.Horizontal, 512, 5, 6);
            vis_set_leaf(st, 5, 4, VisWidgetKind.SpecStereo);
            vis_set_leaf(st, 6, 4, VisWidgetKind.Waterfall);
            vis_set_split(st, 2, 0, loon::Axis.Horizontal, 341, 7, 8);
            vis_set_leaf(st, 7, 2, VisWidgetKind.Oscilloscope);
            vis_set_split(st, 8, 2, loon::Axis.Horizontal, 512, 9, 10);
            vis_set_leaf(st, 9, 8, VisWidgetKind.Goniometer);
            vis_set_leaf(st, 10, 8, VisWidgetKind.AnalogVu);
            st.active_leaf = 3;
        },
        Grid3x3 => {
            vis_set_split(st, 0, -1, loon::Axis.Vertical, 341, 1, 2);
            vis_set_split(st, 1, 0, loon::Axis.Horizontal, 341, 3, 4);
            vis_set_leaf(st, 3, 1, VisWidgetKind.SpecBars);
            vis_set_split(st, 4, 1, loon::Axis.Horizontal, 512, 5, 6);
            vis_set_leaf(st, 5, 4, VisWidgetKind.SpecStereo);
            vis_set_leaf(st, 6, 4, VisWidgetKind.Waterfall);
            vis_set_split(st, 2, 0, loon::Axis.Vertical, 512, 7, 8);
            vis_set_split(st, 7, 2, loon::Axis.Horizontal, 341, 9, 10);
            vis_set_leaf(st, 9, 7, VisWidgetKind.Oscilloscope);
            vis_set_split(st, 10, 7, loon::Axis.Horizontal, 512, 11, 12);
            vis_set_leaf(st, 11, 10, VisWidgetKind.RollingWave);
            vis_set_leaf(st, 12, 10, VisWidgetKind.Goniometer);
            vis_set_split(st, 8, 2, loon::Axis.Horizontal, 341, 13, 14);
            vis_set_leaf(st, 13, 8, VisWidgetKind.PhaseRadar);
            vis_set_split(st, 14, 8, loon::Axis.Horizontal, 512, 15, 16);
            vis_set_leaf(st, 15, 14, VisWidgetKind.AnalogVu);
            vis_set_leaf(st, 16, 14, VisWidgetKind.LoudnessHist);
            st.active_leaf = 3;
        },
    }
    if st.last_area.width > 0 && st.last_area.height > 0 {
        vis_layout_compute_rects(st, st.last_area);
    }
    st.dirty_save = true;
}

fn vis_layout_init(st: VisLayoutState&) {
    st = VisLayoutState { .. };
    vis_layout_apply_preset(st, VisLayoutPreset.HeroTop);
    st.dirty_save = false;
}

fn vis_layout_count_leaves(st: const VisLayoutState&) -> i64 {
    var cnt: i64 = 0;
    for i in VIS_MAX_NODES {
        if st.nodes[i].kind == VisNodeKind.Leaf { cnt += 1; }
    }
    return cnt;
}

recursive fn vis_collect_leaves_dfs(st: const VisLayoutState&, idx: i64, out: i8[9]&, count: i64&, depth: i64) {
    guard depth < VIS_MAX_NODES && idx >= 0 && idx < VIS_MAX_NODES else { return; }
    let n = st.nodes[idx];
    if n.kind == VisNodeKind.Leaf {
        if count < VIS_MAX_LEAVES {
            out[count] = idx as! i8;
            count += 1;
        }
        return;
    }
    if n.kind == VisNodeKind.Split {
        vis_collect_leaves_dfs(st, n.left, out, count, depth + 1);
        vis_collect_leaves_dfs(st, n.right, out, count, depth + 1);
    }
}

fn vis_layout_collect_leaves(st: const VisLayoutState&, out: i8[9]&) -> i64 {
    var count: i64 = 0;
    vis_collect_leaves_dfs(st, st.root_idx, out, count, 0);
    return count;
}

recursive fn vis_first_leaf_in_subtree(st: const VisLayoutState&, idx: i64, depth: i64) -> i8 {
    guard depth < VIS_MAX_NODES && idx >= 0 && idx < VIS_MAX_NODES else { return -1; }
    let n = st.nodes[idx];
    if n.kind == VisNodeKind.Leaf { return idx as! i8; }
    if n.kind == VisNodeKind.Split {
        let l = vis_first_leaf_in_subtree(st, n.left, depth + 1);
        if l >= 0 { return l; }
        return vis_first_leaf_in_subtree(st, n.right, depth + 1);
    }
    return -1;
}

recursive fn vis_subtree_min_len(st: const VisLayoutState&, idx: i64, axis: loon::Axis, min_cell: i64, depth: i64) -> i64 {
    guard depth < VIS_MAX_NODES && idx >= 0 && idx < VIS_MAX_NODES else { return min_cell; }
    let n = st.nodes[idx];
    if n.kind != VisNodeKind.Split { return min_cell; }
    let l = vis_subtree_min_len(st, n.left, axis, min_cell, depth + 1);
    let r = vis_subtree_min_len(st, n.right, axis, min_cell, depth + 1);
    if n.axis == axis { return l + r; }
    return max(l, r);
}

fn vis_split_measure(st: const VisLayoutState&, n: VisSplitNode, axis: loon::Axis, total_len: i64) -> i64 {
    guard total_len > 1 else { return total_len; }
    let min_c: i64 = if axis == loon::Axis.Horizontal { VIS_MIN_CELL_W } else { VIS_MIN_CELL_H };
    let min_l = vis_subtree_min_len(st, n.left, axis, min_c, 0);
    let min_r = vis_subtree_min_len(st, n.right, axis, min_c, 0);
    let slots_l = vis_subtree_min_len(st, n.left, axis, 1, 0);
    let slots_r = vis_subtree_min_len(st, n.right, axis, 1, 0);
    let raw = (total_len * n.ratio_q10 + 512) / 1024;
    if total_len >= min_l + min_r {
        return clamp(raw, min_l, total_len - min_r);
    }
    if total_len >= slots_l + slots_r {
        return clamp(raw, slots_l, total_len - slots_r);
    }
    return clamp(raw, 1, total_len - 1);
}

recursive fn vis_layout_compute_node(st: VisLayoutState&, idx: i64, rect: loon::Rect, depth: i64) {
    guard depth < VIS_MAX_NODES && idx >= 0 && idx < VIS_MAX_NODES else { return; }
    guard rect.width > 0 && rect.height > 0 else { return; }
    st.node_rects[idx] = rect;
    let n = st.nodes[idx];
    if n.kind == VisNodeKind.Leaf {
        st.leaf_rects[idx] = rect;
        return;
    }
    guard n.kind == VisNodeKind.Split else { return; }

    var l_rect = loon::Rect { .. };
    var r_rect = loon::Rect { .. };
    if n.axis == loon::Axis.Horizontal {
        let lw = vis_split_measure(st, n, loon::Axis.Horizontal, rect.width);
        let rw = rect.width - lw;
        l_rect = loon::Rect { rect.x, rect.y, lw as! i32, rect.height };
        r_rect = loon::Rect { rect.x + (lw as! i32), rect.y, rw as! i32, rect.height };
        if lw > 0 && rw > 0 && st.divider_count < VIS_MAX_DIVIDERS {
            let bx = rect.x + (lw as! i32);
            st.dividers[st.divider_count] = SplitDivider {
                node_idx: idx as! i8,
                axis:     loon::Axis.Horizontal,
                rect:     loon::Rect { bx - 1, rect.y, 2, rect.height },
            };
            st.divider_count += 1;
        }
    } else {
        let th = vis_split_measure(st, n, loon::Axis.Vertical, rect.height);
        let bh = rect.height - th;
        l_rect = loon::Rect { rect.x, rect.y, rect.width, th as! i32 };
        r_rect = loon::Rect { rect.x, rect.y + (th as! i32), rect.width, bh as! i32 };
        if th > 0 && bh > 0 && st.divider_count < VIS_MAX_DIVIDERS {
            let by = rect.y + (th as! i32);
            st.dividers[st.divider_count] = SplitDivider {
                node_idx: idx as! i8,
                axis:     loon::Axis.Vertical,
                rect:     loon::Rect { rect.x, by - 1, rect.width, 2 },
            };
            st.divider_count += 1;
        }
    }
    vis_layout_compute_node(st, n.left, l_rect, depth + 1);
    vis_layout_compute_node(st, n.right, r_rect, depth + 1);
}

fn vis_layout_compute_rects(st: VisLayoutState&, area: loon::Rect) {
    st.last_area = area;
    st.divider_count = 0;
    for i in VIS_MAX_NODES {
        st.leaf_rects[i] = loon::Rect { .. };
        st.node_rects[i] = loon::Rect { .. };
    }
    guard area.width > 0 && area.height > 0 else { return; }
    guard st.root_idx >= 0 && st.root_idx < VIS_MAX_NODES else { return; }

    if st.solo_zoom && st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES {
        if st.nodes[st.active_leaf].kind == VisNodeKind.Leaf {
            st.node_rects[st.root_idx] = area;
            st.leaf_rects[st.active_leaf] = area;
            return;
        }
    }
    vis_layout_compute_node(st, st.root_idx, area, 0);
}

fn vis_layout_set_rail_divider(st: VisLayoutState&, rail_rect: loon::Rect) {
    guard rail_rect.width > 0 && rail_rect.height > 0 else { return; }
    guard st.divider_count < VIS_MAX_DIVIDERS else { return; }
    st.dividers[st.divider_count] = SplitDivider {
        node_idx: -1,
        axis:     loon::Axis.Horizontal,
        rect:     loon::Rect { rail_rect.x - 1, rail_rect.y, 2, rail_rect.height },
    };
    st.divider_count += 1;
}

fn vis_layout_hit_divider(st: const VisLayoutState&, x: i32, y: i32) -> i64 {
    let cnt = clamp(st.divider_count, 0, VIS_MAX_DIVIDERS);
    for i in cnt {
        if loon::contains(st.dividers[i].rect, x, y) {
            return i;
        }
    }
    return -1;
}

fn vis_alloc_two_empty(st: const VisLayoutState&, out_a: i64&, out_b: i64&) -> bool {
    out_a = -1;
    out_b = -1;
    for i in VIS_MAX_NODES {
        if st.nodes[i].kind == VisNodeKind.Empty {
            if out_a < 0 {
                out_a = i;
            } else {
                out_b = i;
                return true;
            }
        }
    }
    return false;
}

fn vis_layout_split(st: VisLayoutState&, axis: loon::Axis) -> bool {
    guard vis_layout_count_leaves(st) < VIS_MAX_LEAVES else { return false; }
    guard st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES else { return false; }
    guard st.nodes[st.active_leaf].kind == VisNodeKind.Leaf else { return false; }
    var li: i64 = -1;
    var ri: i64 = -1;
    guard vis_alloc_two_empty(st, li, ri) else { return false; }

    let a = st.active_leaf;
    let old = st.nodes[a];
    let next_w = vis_widget_from_i64(vis_widget_to_i64(old.widget) + 1);
    st.nodes[li] = VisSplitNode {
        kind:         VisNodeKind.Leaf,
        parent:       a,
        widget:       old.widget,
        plugin_idx:   old.plugin_idx,
        milk_idx:     old.milk_idx,
        palette_ovr:  old.palette_ovr,
        surface_mode: old.surface_mode,
        zoom_gain:    old.zoom_gain,
        ..
    };
    st.nodes[ri] = VisSplitNode {
        kind:   VisNodeKind.Leaf,
        parent: a,
        widget: next_w,
        ..
    };
    st.nodes[a] = VisSplitNode {
        kind:      VisNodeKind.Split,
        axis:      axis,
        ratio_q10: VIS_DEFAULT_RATIO_Q10,
        left:      li as! i8,
        right:     ri as! i8,
        parent:    old.parent,
        ..
    };
    st.active_leaf = ri as! i8;
    st.solo_zoom = false;
    st.drag_div_idx = -1;
    if st.last_area.width > 0 && st.last_area.height > 0 {
        vis_layout_compute_rects(st, st.last_area);
    }
    st.dirty_save = true;
    return true;
}

fn vis_layout_close(st: VisLayoutState&) -> bool {
    guard vis_layout_count_leaves(st) > 1 else { return false; }
    guard st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES else { return false; }
    let a = st.active_leaf;
    guard st.nodes[a].kind == VisNodeKind.Leaf else { return false; }
    let p = st.nodes[a].parent;
    guard p >= 0 && p < VIS_MAX_NODES && st.nodes[p].kind == VisNodeKind.Split else { return false; }
    let sib = if st.nodes[p].left == a { st.nodes[p].right } else { st.nodes[p].left };
    guard sib >= 0 && sib < VIS_MAX_NODES else { return false; }

    let gp = st.nodes[p].parent;
    st.nodes[p] = st.nodes[sib];
    st.nodes[p].parent = gp;
    if st.nodes[p].kind == VisNodeKind.Split {
        if st.nodes[p].left >= 0 { st.nodes[st.nodes[p].left].parent = p; }
        if st.nodes[p].right >= 0 { st.nodes[st.nodes[p].right].parent = p; }
    }
    st.nodes[a] = VisSplitNode { .. };
    st.nodes[sib] = VisSplitNode { .. };
    st.active_leaf = vis_first_leaf_in_subtree(st, p, 0);
    st.solo_zoom = false;
    st.drag_div_idx = -1;
    if st.last_area.width > 0 && st.last_area.height > 0 {
        vis_layout_compute_rects(st, st.last_area);
    }
    st.dirty_save = true;
    return true;
}

fn vis_layout_swap_next(st: VisLayoutState&) -> bool {
    var leaves: i8[9] = [-1; 9];
    let cnt = vis_layout_collect_leaves(st, leaves);
    guard cnt >= 2 else { return false; }
    var pos: i64 = -1;
    for i in cnt {
        if leaves[i] == st.active_leaf {
            pos = i;
            break;
        }
    }
    guard pos >= 0 else { return false; }
    let a = leaves[pos];
    let b = leaves[(pos + 1) % cnt];
    let na = st.nodes[a];
    let nb = st.nodes[b];

    st.nodes[a].widget = nb.widget;
    st.nodes[a].plugin_idx = nb.plugin_idx;
    st.nodes[a].milk_idx = nb.milk_idx;
    st.nodes[a].palette_ovr = nb.palette_ovr;
    st.nodes[a].surface_mode = nb.surface_mode;
    st.nodes[a].zoom_gain = nb.zoom_gain;

    st.nodes[b].widget = na.widget;
    st.nodes[b].plugin_idx = na.plugin_idx;
    st.nodes[b].milk_idx = na.milk_idx;
    st.nodes[b].palette_ovr = na.palette_ovr;
    st.nodes[b].surface_mode = na.surface_mode;
    st.nodes[b].zoom_gain = na.zoom_gain;

    st.active_leaf = b;
    st.dirty_save = true;
    return true;
}

fn vis_layout_cycle_widget(st: VisLayoutState&, delta: i64) -> bool {
    guard st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES else { return false; }
    guard st.nodes[st.active_leaf].kind == VisNodeKind.Leaf else { return false; }
    let cur = vis_widget_to_i64(st.nodes[st.active_leaf].widget);
    st.nodes[st.active_leaf].widget = vis_widget_from_i64(cur + delta);
    st.dirty_save = true;
    return true;
}

fn vis_layout_cycle_preset(st: VisLayoutState&, delta: i64) -> bool {
    let cur = vis_preset_to_i64(st.preset);
    vis_layout_apply_preset(st, vis_preset_from_i64(cur + delta));
    return true;
}

fn vis_layout_toggle_solo(st: VisLayoutState&) -> bool {
    guard st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES else { return false; }
    guard st.nodes[st.active_leaf].kind == VisNodeKind.Leaf else { return false; }
    st.solo_zoom = !st.solo_zoom;
    st.drag_div_idx = -1;
    if st.last_area.width > 0 && st.last_area.height > 0 {
        vis_layout_compute_rects(st, st.last_area);
    }
    st.dirty_save = true;
    return true;
}

fn vis_layout_focus_cycle(st: VisLayoutState&, delta: i64) -> bool {
    guard !st.solo_zoom else { return false; }
    var leaves: i8[9] = [-1; 9];
    let cnt = vis_layout_collect_leaves(st, leaves);
    guard cnt >= 2 else { return false; }
    var pos: i64 = 0;
    for i in cnt {
        if leaves[i] == st.active_leaf {
            pos = i;
            break;
        }
    }
    let next = ((pos + delta) % cnt + cnt) % cnt;
    st.active_leaf = leaves[next];
    st.dirty_save = true;
    return true;
}

fn vis_layout_focus_dir(st: VisLayoutState&, dx: i32, dy: i32) -> bool {
    guard !st.solo_zoom && (dx != 0 || dy != 0) else { return false; }
    guard st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES else { return false; }
    let cur = st.leaf_rects[st.active_leaf];
    guard cur.width > 0 && cur.height > 0 else { return false; }
    let cx = (cur.x as i64) * 2 + cur.width;
    let cy = (cur.y as i64) * 2 + cur.height;

    var best:       i8  = -1;
    var best_score: i64 = 0x7FFFFFFFFFFFFFFF;
    for i in VIS_MAX_NODES {
        if (i as! i8) == st.active_leaf || st.nodes[i].kind != VisNodeKind.Leaf { continue; }
        let r = st.leaf_rects[i];
        if r.width <= 0 || r.height <= 0 { continue; }
        let nx = (r.x as i64) * 2 + r.width;
        let ny = (r.y as i64) * 2 + r.height;
        var ok = true;
        if dx > 0 && nx <= cx { ok = false; }
        if dx < 0 && nx >= cx { ok = false; }
        if dy > 0 && ny <= cy { ok = false; }
        if dy < 0 && ny >= cy { ok = false; }
        if !ok { continue; }
        let primary = if dx != 0 { abs(nx - cx) } else { abs(ny - cy) };
        let perp = if dx != 0 { abs(ny - cy) } else { abs(nx - cx) };
        let score = primary + perp * 2;
        if score < best_score {
            best_score = score;
            best = i as! i8;
        }
    }
    guard best >= 0 else { return false; }
    st.active_leaf = best;
    st.dirty_save = true;
    return true;
}

fn vis_layout_resize_active(st: VisLayoutState&, dx: i32, dy: i32) -> bool {
    guard dx != 0 || dy != 0 else { return false; }
    guard !st.solo_zoom && st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES else { return false; }
    let want_axis = if dx != 0 { loon::Axis.Horizontal } else { loon::Axis.Vertical };
    var cur = st.nodes[st.active_leaf].parent;
    var anc:  i8  = -1;
    var hops: i64 = 0;
    while cur >= 0 && cur < VIS_MAX_NODES && hops < VIS_MAX_NODES {
        if st.nodes[cur].kind == VisNodeKind.Split && st.nodes[cur].axis == want_axis {
            anc = cur;
            break;
        }
        cur = st.nodes[cur].parent;
        hops += 1;
    }
    guard anc >= 0 else { return false; }

    var min_q10: i64 = VIS_MIN_RATIO_Q10;
    var max_q10: i64 = VIS_MAX_RATIO_Q10;
    let p_rect = st.node_rects[anc];
    let total_len: i64 = if want_axis == loon::Axis.Horizontal { p_rect.width } else { p_rect.height };
    if total_len > 1 && st.leaf_rects[st.active_leaf].width > 0 && st.leaf_rects[st.active_leaf].height > 0 {
        let min_c: i64 = if want_axis == loon::Axis.Horizontal { VIS_MIN_CELL_W } else { VIS_MIN_CELL_H };
        let min_l = vis_subtree_min_len(st, st.nodes[anc].left, want_axis, min_c, 0);
        let min_r = vis_subtree_min_len(st, st.nodes[anc].right, want_axis, min_c, 0);
        let slots_l = vis_subtree_min_len(st, st.nodes[anc].left, want_axis, 1, 0);
        let slots_r = vis_subtree_min_len(st, st.nodes[anc].right, want_axis, 1, 0);
        var lo_len: i64 = 1;
        var hi_len: i64 = total_len - 1;
        if total_len >= min_l + min_r {
            lo_len = min_l;
            hi_len = total_len - min_r;
        } else if total_len >= slots_l + slots_r {
            lo_len = slots_l;
            hi_len = total_len - slots_r;
        }
        let lo_q10 = (lo_len * 1024 + (total_len / 2)) / total_len;
        let hi_q10 = (hi_len * 1024 + (total_len / 2)) / total_len;
        let c_lo = max(VIS_MIN_RATIO_Q10 as i64, lo_q10);
        let c_hi = min(VIS_MAX_RATIO_Q10 as i64, hi_q10);
        if c_lo <= c_hi {
            min_q10 = c_lo;
            max_q10 = c_hi;
        } else {
            let mid_q = clamp((lo_q10 + hi_q10) / 2, VIS_MIN_RATIO_Q10, VIS_MAX_RATIO_Q10);
            min_q10 = mid_q;
            max_q10 = mid_q;
        }
    }

    let step: i64 = if dx != 0 { dx * 48 } else { dy * 48 };
    let next_r = clamp(st.nodes[anc].ratio_q10 + step, min_q10, max_q10);
    st.nodes[anc].ratio_q10 = next_r as! u16;
    vis_recompute_keeping_rail(st);
    st.dirty_save = true;
    return true;
}

fn vis_layout_reset_active_split(st: VisLayoutState&) -> bool {
    guard st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES else { return false; }
    let p = st.nodes[st.active_leaf].parent;
    guard p >= 0 && p < VIS_MAX_NODES && st.nodes[p].kind == VisNodeKind.Split else { return false; }
    st.nodes[p].ratio_q10 = VIS_DEFAULT_RATIO_Q10;
    if st.last_area.width > 0 && st.last_area.height > 0 {
        vis_layout_compute_rects(st, st.last_area);
    }
    st.dirty_save = true;
    return true;
}

fn vis_recompute_keeping_rail(st: VisLayoutState&) {
    let has_rail = st.divider_count > 0 && st.dividers[st.divider_count - 1].node_idx == -1;
    let rail_div = if has_rail { st.dividers[st.divider_count - 1] } else { SplitDivider { .. } };
    if st.last_area.width > 0 && st.last_area.height > 0 {
        vis_layout_compute_rects(st, st.last_area);
    }
    if has_rail && st.divider_count < VIS_MAX_DIVIDERS {
        st.dividers[st.divider_count] = rail_div;
        st.divider_count += 1;
    }
}

fn vis_layout_handle_mouse(st: VisLayoutState&, mv: loon_terminal::Mouse, tick_count: u64) -> bool {
    if mv.action == loon_terminal::MouseAction.Release {
        if st.drag_div_idx >= 0 {
            st.drag_div_idx = -1;
            return true;
        }
        return false;
    }
    if mv.action == loon_terminal::MouseAction.Move {
        guard st.drag_div_idx >= 0 && st.drag_div_idx < st.divider_count else { return false; }
        let div = st.dividers[st.drag_div_idx];
        let pos = if div.axis == loon::Axis.Horizontal { mv.x } else { mv.y };
        if pos != st.drag_start_pos { st.last_click_div = -1; }
        let delta: i64 = pos - st.drag_start_pos;
        if div.node_idx == -1 {
            let nw = clamp(st.drag_start_ratio - delta, VIS_METER_RAIL_MIN, VIS_METER_RAIL_MAX) as! u16;
            if nw != st.meter_rail_width {
                st.meter_rail_width = nw;
                st.dirty_save = true;
            }
            return true;
        }
        let ni = div.node_idx as i64;
        guard ni >= 0 && ni < VIS_MAX_NODES && st.nodes[ni].kind == VisNodeKind.Split else { return false; }
        let p_rect = st.node_rects[ni];
        let total_len: i64 = if div.axis == loon::Axis.Horizontal { p_rect.width } else { p_rect.height };
        guard total_len > 1 else { return false; }
        let min_c: i64 = if div.axis == loon::Axis.Horizontal { VIS_MIN_CELL_W } else { VIS_MIN_CELL_H };
        let min_l = vis_subtree_min_len(st, st.nodes[ni].left, div.axis, min_c, 0);
        let min_r = vis_subtree_min_len(st, st.nodes[ni].right, div.axis, min_c, 0);
        let lo = if total_len >= min_l + min_r { min_l } else { 1 };
        let hi = if total_len >= min_l + min_r { total_len - min_r } else { total_len - 1 };
        let start_left = (total_len * st.drag_start_ratio + 512) / 1024;
        let target_left = clamp(start_left + delta, lo, hi);
        let new_q10 = clamp((target_left * 1024 + (total_len / 2)) / total_len, VIS_MIN_RATIO_Q10, VIS_MAX_RATIO_Q10);
        st.nodes[ni].ratio_q10 = new_q10 as! u16;
        st.dirty_save = true;
        vis_recompute_keeping_rail(st);
        return true;
    }
    if mv.action == loon_terminal::MouseAction.Press && mv.button == loon_terminal::MouseButton.Left {
        let hit = vis_layout_hit_divider(st, mv.x, mv.y);
        if hit >= 0 {
            let div = st.dividers[hit];
            let is_dbl = st.last_click_div == hit
                && tick_count >= st.last_click_tick
                && (tick_count - st.last_click_tick) <= VIS_DBLCLICK_TICKS;
            if is_dbl {
                st.last_click_div = -1;
                st.drag_div_idx = -1;
                if div.node_idx == -1 {
                    st.meter_rail_width = VIS_METER_RAIL_DEFAULT;
                } else if div.node_idx >= 0 && div.node_idx < VIS_MAX_NODES {
                    st.nodes[div.node_idx].ratio_q10 = VIS_DEFAULT_RATIO_Q10;
                    vis_recompute_keeping_rail(st);
                }
                st.dirty_save = true;
                return true;
            }
            st.last_click_div = hit;
            st.last_click_tick = tick_count;
            st.drag_div_idx = hit;
            st.drag_start_pos = if div.axis == loon::Axis.Horizontal { mv.x } else { mv.y };
            st.drag_start_ratio = if div.node_idx == -1 { st.meter_rail_width } else { st.nodes[div.node_idx].ratio_q10 };
            return true;
        }
        st.last_click_div = -1;
        for i in VIS_MAX_NODES {
            if st.nodes[i].kind == VisNodeKind.Leaf && loon::contains(st.leaf_rects[i], mv.x, mv.y) {
                if (i as! i8) != st.active_leaf {
                    st.active_leaf = i as! i8;
                    st.dirty_save = true;
                    return true;
                }
                return false;
            }
        }
    }
    return false;
}

fn vis_node_kind_to_i64(k: VisNodeKind) -> i64 {
    return match k { Empty => 0, Split => 1, Leaf => 2 };
}

fn vis_node_kind_from_i64(v: i64) -> VisNodeKind {
    if v == 1 { return VisNodeKind.Split; }
    if v == 2 { return VisNodeKind.Leaf; }
    return VisNodeKind.Empty;
}

fn vis_json_kv_int(out: u8[>..]&, comma: bool, key: const u8[:], val: i64) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_int(out, val);
}

fn vis_json_kv_bool(out: u8[>..]&, comma: bool, key: const u8[:], val: bool) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_bool(out, val);
}

fn vis_layout_save_json(st: const VisLayoutState&, path: const u8[:]) -> bool {
    guard path.len > 0 else { return false; }
    var out: u8[>..] = [];
    out.push('{');
    vis_json_kv_int(out, false, "version", 1);
    vis_json_kv_int(out, true, "preset", vis_preset_to_i64(st.preset));
    vis_json_kv_int(out, true, "root_idx", st.root_idx);
    vis_json_kv_int(out, true, "active_leaf", st.active_leaf);
    vis_json_kv_bool(out, true, "solo_zoom", st.solo_zoom);
    vis_json_kv_bool(out, true, "show_meter_rail", st.show_meter_rail);
    vis_json_kv_int(out, true, "meter_rail_width", st.meter_rail_width);
    if st.theme_name_len > 0 {
        out.push(',');
        json::format_key(out, "theme");
        let tlen = min(st.theme_name_len as i64, 32);
        json::format_string(out, st.theme_name[..tlen]);
    }
    vis_json_kv_int(out, true, "q_split_pct", clamp(st.q_split_pct, VIS_Q_SPLIT_MIN, VIS_Q_SPLIT_MAX));
    vis_json_kv_int(out, true, "q_right_split_pct", clamp(st.q_right_split_pct, VIS_Q_RIGHT_SPLIT_MIN, VIS_Q_RIGHT_SPLIT_MAX));
    if st.last_browser_dir_len > 0 {
        out.push(',');
        json::format_key(out, "last_browser_dir");
        let dlen = min(st.last_browser_dir_len as i64, 256);
        json::format_string(out, st.last_browser_dir[..dlen]);
    }
    out.push(',');
    json::format_key(out, "nodes");
    out.push('[');
    for i in VIS_MAX_NODES {
        if i > 0 { out.push(','); }
        let n = st.nodes[i];
        out.push('{');
        vis_json_kv_int(out, false, "kind", vis_node_kind_to_i64(n.kind));
        vis_json_kv_int(out, true, "axis", if n.axis == loon::Axis.Vertical { 1 } else { 0 });
        vis_json_kv_int(out, true, "ratio_q10", n.ratio_q10);
        vis_json_kv_int(out, true, "left", n.left);
        vis_json_kv_int(out, true, "right", n.right);
        vis_json_kv_int(out, true, "parent", n.parent);
        vis_json_kv_int(out, true, "widget", vis_widget_to_i64(n.widget));
        vis_json_kv_int(out, true, "plugin_idx", n.plugin_idx);
        vis_json_kv_int(out, true, "milk_idx", n.milk_idx);
        vis_json_kv_int(out, true, "palette_ovr", n.palette_ovr);
        vis_json_kv_int(out, true, "surface_mode", n.surface_mode);
        vis_json_kv_int(out, true, "zoom_gain", n.zoom_gain);
        out.push('}');
    }
    out.push(']');
    out.push('}');
    out.push('\n');
    return write_file_atomic(path, out[..]);
}

recursive fn vis_validate_node(
    st:         const VisLayoutState&,
    idx:        i64,
    exp_parent: i8,
    visited:    bool[17]&,
    leaf_cnt:   i64&,
    depth:      i64,
) -> bool {
    guard depth < VIS_MAX_NODES && idx >= 0 && idx < VIS_MAX_NODES else { return false; }
    guard !visited[idx] else { return false; }
    visited[idx] = true;
    let n = st.nodes[idx];
    guard n.parent == exp_parent else { return false; }
    if n.kind == VisNodeKind.Leaf {
        leaf_cnt += 1;
        return leaf_cnt <= VIS_MAX_LEAVES;
    }
    guard n.kind == VisNodeKind.Split else { return false; }
    guard n.left >= 0 && n.left < VIS_MAX_NODES && n.right >= 0 && n.right < VIS_MAX_NODES else { return false; }
    guard n.left != n.right else { return false; }
    guard vis_validate_node(st, n.left, idx as! i8, visited, leaf_cnt, depth + 1) else { return false; }
    return vis_validate_node(st, n.right, idx as! i8, visited, leaf_cnt, depth + 1);
}

fn vis_layout_validate_tree(st: const VisLayoutState&) -> bool {
    guard st.root_idx >= 0 && st.root_idx < VIS_MAX_NODES else { return false; }
    guard st.active_leaf >= 0 && st.active_leaf < VIS_MAX_NODES else { return false; }
    var visited:  bool[17] = [false; 17];
    var leaf_cnt: i64      = 0;
    guard vis_validate_node(st, st.root_idx, -1, visited, leaf_cnt, 0) else { return false; }
    guard leaf_cnt >= 1 && leaf_cnt <= VIS_MAX_LEAVES else { return false; }
    guard visited[st.active_leaf] && st.nodes[st.active_leaf].kind == VisNodeKind.Leaf else { return false; }
    for i in VIS_MAX_NODES {
        if !visited[i] && st.nodes[i].kind != VisNodeKind.Empty { return false; }
    }
    return true;
}

fn vis_read_node_json(r: json::Reader&, out: VisSplitNode&) {
    out = VisSplitNode { .. };
    json::each_member(r) { k =>
        if k == "kind" { out.kind = vis_node_kind_from_i64(json::read_int(r)); }
        else if k == "axis" { out.axis = if json::read_int(r) != 0 { loon::Axis.Vertical } else { loon::Axis.Horizontal }; }
        else if k == "ratio_q10" { out.ratio_q10 = clamp(json::read_int(r), VIS_MIN_RATIO_Q10, VIS_MAX_RATIO_Q10) as! u16; }
        else if k == "left" { out.left = clamp(json::read_int(r), -1, 127) as! i8; }
        else if k == "right" { out.right = clamp(json::read_int(r), -1, 127) as! i8; }
        else if k == "parent" { out.parent = clamp(json::read_int(r), -1, 127) as! i8; }
        else if k == "widget" { out.widget = vis_widget_from_i64(json::read_int(r)); }
        else if k == "plugin_idx" { out.plugin_idx = clamp(json::read_int(r), -32768, 32767) as! i16; }
        else if k == "milk_idx" { out.milk_idx = clamp(json::read_int(r), -32768, 32767) as! i16; }
        else if k == "palette_ovr" { out.palette_ovr = clamp(json::read_int(r), -32768, 32767) as! i16; }
        else if k == "surface_mode" { out.surface_mode = clamp(json::read_int(r), 0, 255) as! u8; }
        else if k == "zoom_gain" { out.zoom_gain = clamp(json::read_int(r), 0, 255) as! u8; }
        else { json::skip(r); }
    };
}

fn vis_layout_load_json(st: VisLayoutState&, path: const u8[:]) -> bool {
    guard path.len > 0 else { return false; }
    var raw: u8[>..] = [];
    guard read_file(path, raw) && raw.len > 0 else { return false; }

    var tmp = VisLayoutState { .. };
    vis_reset_nodes(tmp);
    var r = json::reader(raw[..]);
    var has_root = false;
    var has_nodes = false;
    var n_count: i64 = 0;
    var too_many = false;
    var str_scratch: u8[>..] = [];

    json::each_member(r) { key =>
        if key == "preset" { tmp.preset = vis_preset_from_i64(json::read_int(r)); }
        else if key == "theme" {
            let tn = json::read_string(r, str_scratch);
            let tl = min(tn.len, 32);
            for ti in tl { tmp.theme_name[ti] = tn[ti]; }
            tmp.theme_name_len = tl as! u8;
        }
        else if key == "root_idx" {
            let rv = json::read_int(r);
            if rv >= 0 && rv < VIS_MAX_NODES {
                tmp.root_idx = rv as! i8;
                has_root = true;
            }
        }
        else if key == "active_leaf" {
            tmp.active_leaf = clamp(json::read_int(r), -1, 127) as! i8;
        }
        else if key == "solo_zoom" { tmp.solo_zoom = json::read_bool(r); }
        else if key == "show_meter_rail" { tmp.show_meter_rail = json::read_bool(r); }
        else if key == "meter_rail_width" {
            tmp.meter_rail_width = clamp(json::read_int(r), VIS_METER_RAIL_MIN, VIS_METER_RAIL_MAX) as! u16;
        }
        else if key == "q_split_pct" {
            tmp.q_split_pct = clamp(json::read_int(r), VIS_Q_SPLIT_MIN, VIS_Q_SPLIT_MAX) as! i32;
        }
        else if key == "q_right_split_pct" {
            tmp.q_right_split_pct = clamp(json::read_int(r), VIS_Q_RIGHT_SPLIT_MIN, VIS_Q_RIGHT_SPLIT_MAX) as! i32;
        }
        else if key == "last_browser_dir" {
            let bd = json::read_string(r, str_scratch);
            let bl = min(bd.len, 256);
            for bi in bl { tmp.last_browser_dir[bi] = bd[bi]; }
            tmp.last_browser_dir_len = bl as! u16;
        }
        else if key == "nodes" {
            has_nodes = true;
            json::each_element(r) {
                if n_count < VIS_MAX_NODES {
                    var node = VisSplitNode { .. };
                    vis_read_node_json(r, node);
                    tmp.nodes[n_count] = node;
                    n_count += 1;
                } else {
                    too_many = true;
                    json::skip(r);
                }
            };
        }
        else { json::skip(r); }
    };

    guard json::finish(r) && !too_many && has_root && has_nodes else { return false; }
    guard n_count > 0 && n_count <= VIS_MAX_NODES else { return false; }
    guard vis_layout_validate_tree(tmp) else { return false; }

    tmp.last_area = st.last_area;
    st = tmp;
    st.dirty_save = false;
    st.drag_div_idx = -1;
    st.last_click_div = -1;
    if st.last_area.width > 0 && st.last_area.height > 0 {
        vis_layout_compute_rects(st, st.last_area);
    }
    return true;
}
