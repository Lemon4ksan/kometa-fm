// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Unified themed UI kit built over `vendor/loon` and `g_ui_styles`: hitbox registry,
// windows/modals, scrollable menus, buttons/pills/toggles, text & masked secret inputs,
// metadata rows/badges, Spotify-style transport bar, and declarative JSON `UiNode` renderer.
namespace kometa_tui;

import std;
import json;
import loon from "nicodes/loon@v0.7.1";
import kometa from "..";
import kometa_ipc from "../ipc";

const UI_HIT_CAP:       i64 = 128;
const UI_NODE_CAP:      i64 = 256;
const UI_MAX_DEPTH:     i64 = 24;
const UI_ROW_CHILD_CAP: i64 = 32;

enum UiHitRole {
    None,
    Button,
    Pill,
    Toggle,
    Select,
    Input,
    Slider,
    MenuRow,
    CloseWindow,
    Transport,
    Custom,
}

// Interactive bounding box registered during frame paint so views avoid hardcoded coordinate tables.
struct UiHitBox {
    rect:    loon::Rect = loon::Rect { .. },
    role:    UiHitRole  = UiHitRole.None,
    tag:     i32        = 0,
    index:   i32        = 0,
    enabled: bool       = true,
    id:      u8[64]     = [0; 64],
    id_len:  u8         = 0,
}

// Per-frame hitbox collection supporting reverse-order (topmost-wins) hit testing.
struct UiHitRegistry {
    boxes: UiHitBox[128] = [UiHitBox { .. }; 128],
    count: i64           = 0,
}

fn id_str(b: const UiHitBox&) -> const u8[:] {
    return kometa_ipc::ipc_text(b.id[..], b.id_len);
}

fn clear(reg: UiHitRegistry&) {
    reg.count = 0;
}

fn add(
    reg:     UiHitRegistry&,
    rect:    loon::Rect,
    id:      const u8[:],
    role:    UiHitRole = UiHitRole.Button,
    tag:     i32       = 0,
    index:   i32       = 0,
    enabled: bool      = true,
) -> bool {
    guard rect.width > 0 && rect.height > 0 && reg.count < UI_HIT_CAP else { return false; }
    var box = UiHitBox {
        rect:    rect,
        role:    role,
        tag:     tag,
        index:   index,
        enabled: enabled,
        ..
    };
    kometa_ipc::ipc_set_text8(box.id[..], box.id_len, id);
    reg.boxes[reg.count] = box;
    reg.count += 1;
    return true;
}

// Returns the index of the topmost registered `UiHitBox` containing `(x, y)`, or `-1`.
fn hit_test(reg: const UiHitRegistry&, x: i32, y: i32) -> i64 {
    let n = clamp(reg.count, 0, UI_HIT_CAP);
    for rev in n {
        let i = n - 1 - rev;
        if loon::contains(reg.boxes[i].rect, x, y) {
            return i;
        }
    }
    return -1;
}

fn hit_id(reg: const UiHitRegistry&, x: i32, y: i32) -> const u8[:] {
    let idx = reg.hit_test(x, y);
    if idx < 0 { return ""; }
    return reg.boxes[idx].id_str();
}

fn find_by_id(reg: const UiHitRegistry&, id: const u8[:]) -> i64 {
    let n = clamp(reg.count, 0, UI_HIT_CAP);
    for rev in n {
        let i = n - 1 - rev;
        if reg.boxes[i].id_str() == id { return i; }
    }
    return -1;
}

fn rect_of(reg: const UiHitRegistry&, id: const u8[:]) -> loon::Rect, bool {
    let idx = reg.find_by_id(id);
    if idx < 0 { return loon::Rect { .. }, false; }
    return reg.boxes[idx].rect, true;
}

fn ui_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        let ca = if a[i] >= 'A' && a[i] <= 'Z' { a[i] + 32 } else { a[i] };
        let cb = if b[i] >= 'A' && b[i] <= 'Z' { b[i] + 32 } else { b[i] };
        if ca != cb { return false; }
    }
    return true;
}

fn ui_style_for_variant(variant: const u8[:], on_surface: bool = true) -> loon::Style {
    tui_theme_ensure_init();
    if variant.len == 0 || ui_eq_ci(variant, "default") {
        return if on_surface { g_ui_styles.surface } else { g_ui_styles.deck };
    }
    if ui_eq_ci(variant, "accent") || ui_eq_ci(variant, "primary") || ui_eq_ci(variant, "info") {
        return if on_surface { g_ui_styles.surface_accent } else { g_ui_styles.accent };
    }
    if ui_eq_ci(variant, "ok") || ui_eq_ci(variant, "success") {
        return if on_surface { g_ui_styles.surface_ok } else { g_ui_styles.ok };
    }
    if ui_eq_ci(variant, "warn") || ui_eq_ci(variant, "warning") {
        return if on_surface { g_ui_styles.surface_warn } else { g_ui_styles.warn };
    }
    if ui_eq_ci(variant, "danger") || ui_eq_ci(variant, "clip") || ui_eq_ci(variant, "error") {
        return g_ui_styles.clip;
    }
    if ui_eq_ci(variant, "dim") || ui_eq_ci(variant, "muted") {
        return if on_surface { g_ui_styles.surface_dim } else { g_ui_styles.dim };
    }
    if ui_eq_ci(variant, "active") || ui_eq_ci(variant, "selected") {
        return g_ui_styles.sel_row;
    }
    if ui_eq_ci(variant, "play") { return g_ui_styles.badge_play; }
    if ui_eq_ci(variant, "pause") { return g_ui_styles.badge_pause; }
    if ui_eq_ci(variant, "xfade") || ui_eq_ci(variant, "magenta") {
        return if on_surface { g_ui_styles.badge_xfade } else { g_ui_styles.magenta };
    }
    if ui_eq_ci(variant, "deck") { return g_ui_styles.deck; }
    return if on_surface { g_ui_styles.surface } else { g_ui_styles.deck };
}

fn ui_centered_rect(area: loon::Rect, want_w: i32, want_h: i32) -> loon::Rect {
    let w = clamp(want_w, 0, max(0, area.width));
    let h = clamp(want_h, 0, max(0, area.height));
    let x = area.x + max(0, (area.width - w) / 2);
    let y = area.y + max(0, (area.height - h) / 2);
    return loon::Rect { x, y, w, h };
}

struct UiWindowOptions {
    title:        const u8[:]      = "",
    footer:       const u8[:]      = "",
    focused:      bool             = true,
    closable:     bool             = true,
    close_id:     const u8[:]      = "close",
    close_label:  const u8[:]      = "[X]",
    border_kind:  loon::BorderKind = loon::BorderKind.Rounded,
    shadow:       bool             = false,
    centered:     bool             = false,
    max_w:        i32              = 0,
    max_h:        i32              = 0,
    scroll_total: i64              = 0,
    scroll_pos:   i64              = 0,
    scroll_view:  i64              = 0,
    surface_bg:   bool             = true,
    dim_backdrop: bool             = false,
    close_tag:    i32              = 0,
}

struct UiWindowLayout {
    outer:      loon::Rect = loon::Rect { .. },
    inner:      loon::Rect = loon::Rect { .. },
    close_rect: loon::Rect = loon::Rect { .. },
}

// Draws a themed window frame with optional centered bounding, close `[X]` hitbox,
// bottom footer hint, and right-edge scroll indicator.
fn ui_window(frame: loon::Frame&, area: loon::Rect, opts: UiWindowOptions, hits: UiHitRegistry&) -> UiWindowLayout {
    tui_theme_ensure_init();
    let clipped = loon::intersect(frame.area, area);
    let want_w = if opts.max_w > 0 { min(clipped.width, opts.max_w) } else { clipped.width };
    let want_h = if opts.max_h > 0 { min(clipped.height, opts.max_h) } else { clipped.height };
    let outer = if opts.centered {
        ui_centered_rect(clipped, want_w, want_h)
    } else {
        loon::Rect { clipped.x, clipped.y, want_w, want_h }
    };
    guard outer.width >= 4 && outer.height >= 3 else {
        return UiWindowLayout { outer: outer, inner: loon::Rect { .. }, .. };
    }

    if opts.dim_backdrop {
        loon::style_area(frame, clipped, loon::StylePatch {
            fg:   loon::ColorChange.Set { g_ui_styles.border_idle.fg },
            bg:   loon::ColorChange.Set { g_ui_styles.deck.bg },
            bold: loon::Toggle.Off,
            dim:  loon::Toggle.On,
            ..
        });
    }
    if opts.shadow {
        loon::shadow(frame, outer);
    }
    let bg_st = if opts.surface_bg { g_ui_styles.surface } else { g_ui_styles.deck };
    let border_st = if opts.focused { g_ui_styles.border_active } else { g_ui_styles.border_idle };

    let close_w = if opts.closable { loon::text_width(opts.close_label) as i32 } else { 0 };
    let title_budget = max(0, (outer.width - 4 - (if close_w > 0 { close_w + 1 } else { 0 })) as i64);
    var title_buf: u8[..256] = [];
    if opts.title.len > 0 && title_budget >= 3 {
        tui_utf8_truncate_dots(opts.title, title_budget, title_buf);
    }
    var foot_buf: u8[..256] = [];
    if opts.footer.len > 0 && outer.width >= 8 {
        tui_utf8_truncate_dots(opts.footer, outer.width - 4, foot_buf);
    }

    let titles: loon::Title[2] = [
        loon::Title { text: title_buf[..], align: loon::Align.Left, bottom: false, style: border_st, .. },
        loon::Title { text: foot_buf[..], align: loon::Align.Left, bottom: true, style: g_ui_styles.surface_dim, .. },
    ];
    let blk = loon::Block {
        style:  bg_st,
        border: loon::Border { style: border_st, kind: opts.border_kind, .. },
        ..
    };
    var inner_r = loon::draw_block(frame, outer, blk, titles[..]);

    var close_rect = loon::Rect { .. };
    if opts.closable && close_w > 0 && outer.width >= close_w + 5 {
        let cx = outer.x + outer.width - 2 - close_w;
        close_rect = loon::Rect { cx, outer.y, close_w, 1 };
        loon::text(frame, outer, cx, outer.y, opts.close_label, g_ui_styles.badge_pause);
        let _ = hits.add(close_rect, opts.close_id, UiHitRole.CloseWindow, opts.close_tag, 0, true);
    }

    if opts.scroll_total > opts.scroll_view && opts.scroll_view > 0 && inner_r.height >= 2 && inner_r.width >= 3 {
        let rail = loon::Rect { inner_r.x, inner_r.y, inner_r.width, inner_r.height };
        loon::scrollbar(frame, rail, loon::ScrollbarState {
            content_length:  opts.scroll_total as! u32,
            position:        max(0, opts.scroll_pos) as! u32,
            viewport_length: opts.scroll_view as! u32,
        }, loon::Scrollbar {
            side:        loon::ScrollbarSide.Right,
            style:       g_ui_styles.surface_dim,
            thumb_style: g_ui_styles.surface_accent,
            ..
        });
        inner_r.width = max(0, inner_r.width - 1);
    }
    return UiWindowLayout { outer: outer, inner: inner_r, close_rect: close_rect };
}

fn ui_modal(
    frame:        loon::Frame&,
    area:         loon::Rect,
    title:        const u8[:],
    want_w:       i32,
    want_h:       i32,
    hits:         UiHitRegistry&,
    footer:       const u8[:] = "",
    close_id:     const u8[:] = "close",
    scroll_total: i64         = 0,
    scroll_pos:   i64         = 0,
    scroll_view:  i64         = 0,
) -> UiWindowLayout {
    return ui_window(frame, area, UiWindowOptions {
        title:        title,
        footer:       footer,
        focused:      true,
        closable:     true,
        close_id:     close_id,
        shadow:       true,
        centered:     true,
        max_w:        want_w,
        max_h:        want_h,
        scroll_total: scroll_total,
        scroll_pos:   scroll_pos,
        scroll_view:  scroll_view,
        surface_bg:   true,
        dim_backdrop: true,
        ..
    }, hits);
}

struct UiMenuState {
    list:      loon::ListState = loon::ListState { selected: 0, offset: 0 },
    hover:     i64             = -1,
    last_rect: loon::Rect      = loon::Rect { .. },
}

struct UiMenuOptions {
    focused:        bool        = true,
    marker:         const u8[:] = "> ",
    id_prefix:      const u8[:] = "menu",
    show_scrollbar: bool        = true,
    wrap_nav:       bool        = true,
    surface_bg:     bool        = true,
    tag:            i32         = 0,
}

struct UiMenuResult {
    changed:   bool = false,
    activated: bool = false,
    index:     i64  = -1,
}

fn ui_menu(
    frame: loon::Frame&,
    area:  loon::Rect,
    items: const u8[:][:],
    state: UiMenuState&,
    hits:  UiHitRegistry&,
    opts:  UiMenuOptions = UiMenuOptions { .. },
) {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    state.last_rect = clip;
    let base_st = if opts.surface_bg { g_ui_styles.surface } else { g_ui_styles.deck };
    loon::fill(frame, clip, base_st);
    guard clip.width >= 2 && clip.height >= 1 else { return; }

    let total = items.len;
    if total == 0 {
        state.list.selected = -1;
        state.list.offset = 0;
        return;
    }

    let vis = clip.height as i64;
    state.list.selected = clamp(state.list.selected, 0, total - 1);
    state.list.offset = clamp(state.list.offset, 0, max(0, total - vis));
    if state.list.selected < state.list.offset { state.list.offset = state.list.selected; }
    if state.list.selected >= state.list.offset + vis { state.list.offset = state.list.selected - vis + 1; }

    let has_sb = opts.show_scrollbar && total > vis && clip.width >= 5;
    let row_w = if has_sb { clip.width - 1 } else { clip.width };
    let marker_w = loon::text_width(opts.marker);

    var fit_buf: u8[..512] = [];
    var row_buf: u8[..512] = [];
    for vr in min(vis, total - state.list.offset) {
        let idx = state.list.offset + vr;
        let is_sel = idx == state.list.selected;
        let is_hov = !is_sel && idx == state.hover;
        let st = if is_sel && opts.focused {
            g_ui_styles.sel_row
        } else if is_sel {
            g_ui_styles.surface_warn
        } else if is_hov {
            g_ui_styles.surface_accent
        } else {
            base_st
        };

        let avail_cols = max(1, row_w - marker_w);
        tui_utf8_truncate_dots(items[idx], avail_cols, fit_buf);
        row_buf.clear();
        if is_sel {
            row_buf.append(opts.marker);
        } else {
            for _ in min(marker_w, 8) { row_buf.push(' '); }
        }
        row_buf.append(fit_buf[..]);

        let rr = loon::Rect { clip.x, clip.y + (vr as i32), row_w, 1 };
        loon::fill(frame, rr, st);
        loon::text(frame, rr, rr.x, rr.y, row_buf[..], st);
        var row_id: u8[..64] = [];
        let pfx = if opts.id_prefix.len > 0 { opts.id_prefix } else { "menu" };
        row_id.append(pfx[..min(pfx.len, 48)]);
        row_id.push(':');
        format_uint(row_id, idx as u64, 10, 0, ' ');
        let _ = hits.add(rr, row_id[..], UiHitRole.MenuRow, opts.tag, idx as! i32, true);
    }

    if has_sb {
        loon::scrollbar(frame, clip, loon::ScrollbarState {
            content_length:  total as! u32,
            position:        state.list.offset as! u32,
            viewport_length: vis as! u32,
        }, loon::Scrollbar {
            side:        loon::ScrollbarSide.Right,
            style:       g_ui_styles.surface_dim,
            thumb_style: g_ui_styles.surface_accent,
            ..
        });
    }
}

fn ui_menu_move_sel(state: UiMenuState&, count: i64, delta: i64, wrap: bool) -> bool {
    guard count > 0 else {
        state.list.selected = -1;
        state.list.offset = 0;
        return false;
    }
    let prev = clamp(state.list.selected, 0, count - 1);
    if wrap && abs(delta) == 1 {
        state.list.selected = ((prev + delta) % count + count) % count;
    } else {
        state.list.selected = prev;
        loon::list_move(state.list, count, delta);
    }
    return state.list.selected != prev;
}

fn ui_menu_handle_event(state: UiMenuState&, count: i64, event: loon_terminal::Event, wrap: bool = true) -> UiMenuResult {
    guard count > 0 else { return UiMenuResult { .. }; }
    let vis = max(1, state.last_rect.height as i64);
    match event {
        Key kv => {
            let key = kv.key;
            if key.action == loon_terminal::KeyAction.Release { return UiMenuResult { .. }; }
            if key.code == loon_terminal::KeyCode.Up || (key.code == loon_terminal::KeyCode.Character && key.scalar == 'k') {
                let chg = ui_menu_move_sel(state, count, -1, wrap);
                return UiMenuResult { changed: chg, activated: false, index: state.list.selected };
            }
            if key.code == loon_terminal::KeyCode.Down || (key.code == loon_terminal::KeyCode.Character && key.scalar == 'j') {
                let chg = ui_menu_move_sel(state, count, 1, wrap);
                return UiMenuResult { changed: chg, activated: false, index: state.list.selected };
            }
            if key.code == loon_terminal::KeyCode.PageUp {
                let chg = ui_menu_move_sel(state, count, -vis, false);
                return UiMenuResult { changed: chg, activated: false, index: state.list.selected };
            }
            if key.code == loon_terminal::KeyCode.PageDown {
                let chg = ui_menu_move_sel(state, count, vis, false);
                return UiMenuResult { changed: chg, activated: false, index: state.list.selected };
            }
            if key.code == loon_terminal::KeyCode.Home {
                let chg = state.list.selected != 0;
                state.list.selected = 0;
                return UiMenuResult { changed: chg, activated: false, index: 0 };
            }
            if key.code == loon_terminal::KeyCode.End {
                let chg = state.list.selected != count - 1;
                state.list.selected = count - 1;
                return UiMenuResult { changed: chg, activated: false, index: count - 1 };
            }
            if key.code == loon_terminal::KeyCode.Enter {
                state.list.selected = clamp(state.list.selected, 0, count - 1);
                return UiMenuResult { changed: false, activated: true, index: state.list.selected };
            }
            return UiMenuResult { .. };
        },
        Mouse mv => {
            let m = mv.mouse;
            guard loon::contains(state.last_rect, m.x, m.y) else {
                if m.action == loon_terminal::MouseAction.Move { state.hover = -1; }
                return UiMenuResult { .. };
            }
            let row_idx = state.list.offset + (m.y - state.last_rect.y);
            if m.action == loon_terminal::MouseAction.Move {
                state.hover = if row_idx >= 0 && row_idx < count { row_idx } else { -1 };
                return UiMenuResult { .. };
            }
            if m.action == loon_terminal::MouseAction.Scroll {
                if m.button == loon_terminal::MouseButton.WheelUp {
                    let chg = ui_menu_move_sel(state, count, -1, false);
                    return UiMenuResult { changed: chg, activated: false, index: state.list.selected };
                }
                if m.button == loon_terminal::MouseButton.WheelDown {
                    let chg = ui_menu_move_sel(state, count, 1, false);
                    return UiMenuResult { changed: chg, activated: false, index: state.list.selected };
                }
                return UiMenuResult { .. };
            }
            if m.action == loon_terminal::MouseAction.Press && m.button == loon_terminal::MouseButton.Left {
                if row_idx >= 0 && row_idx < count {
                    let was_same = state.list.selected == row_idx;
                    state.list.selected = row_idx;
                    return UiMenuResult { changed: !was_same, activated: true, index: row_idx };
                }
            }
            return UiMenuResult { .. };
        },
        _ => { return UiMenuResult { .. }; },
    }
}

fn ui_format_bracketed(label: const u8[:], padded: bool, out: u8[..256]&) {
    out.clear();
    if label.len >= 2 && label[0] == '[' && label[label.len - 1] == ']' {
        let take = min(label.len, 256);
        out.append(label[..take]);
        return;
    }
    let space = if padded { 4 } else { 2 };
    var fit: u8[..252] = [];
    tui_utf8_truncate_dots(label, 256 - space, fit);
    out.append(if padded { "[ " } else { "[" });
    out.append(fit[..]);
    out.append(if padded { " ]" } else { "]" });
}

fn ui_draw_interactive_chip(
    frame:    loon::Frame&,
    area:     loon::Rect,
    id:       const u8[:],
    text_s:   const u8[:],
    role:     UiHitRole,
    hits:     UiHitRegistry&,
    active:   bool,
    focused:  bool,
    disabled: bool,
    variant:  const u8[:],
    tag:      i32,
    index:    i32,
) -> loon::Rect {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 2 && clip.height >= 1 else { return loon::Rect { .. }; }

    let need_w = loon::text_width(text_s) as i32;
    let draw_w = min(clip.width, max(1, need_w));
    let rect = loon::Rect { clip.x, clip.y, draw_w, 1 };
    let st = if disabled {
        g_ui_styles.surface_dim
    } else if active || focused {
        g_ui_styles.sel_row
    } else if variant.len > 0 {
        ui_style_for_variant(variant, true)
    } else {
        g_ui_styles.surface_accent
    };
    var fit: u8[..256] = [];
    tui_utf8_truncate_dots(text_s, draw_w, fit);
    loon::fill(frame, rect, st);
    loon::text(frame, rect, rect.x, rect.y, fit[..], st);
    let _ = hits.add(rect, id, role, tag, index, !disabled);
    return rect;
}

fn ui_button(
    frame:    loon::Frame&,
    area:     loon::Rect,
    id:       const u8[:],
    label:    const u8[:],
    hits:     UiHitRegistry&,
    active:   bool        = false,
    focused:  bool        = false,
    disabled: bool        = false,
    variant:  const u8[:] = "",
    tag:      i32         = 0,
    index:    i32         = 0,
) -> loon::Rect {
    var buf: u8[..256] = [];
    ui_format_bracketed(label, area.width >= (loon::text_width(label) as i32) + 4, buf);
    return ui_draw_interactive_chip(frame, area, id, buf[..], UiHitRole.Button, hits, active, focused, disabled, variant, tag, index);
}

fn ui_pill(
    frame:    loon::Frame&,
    area:     loon::Rect,
    id:       const u8[:],
    label:    const u8[:],
    hits:     UiHitRegistry&,
    active:   bool        = false,
    disabled: bool        = false,
    variant:  const u8[:] = "",
    tag:      i32         = 0,
    index:    i32         = 0,
) -> loon::Rect {
    var buf: u8[..256] = [];
    ui_format_bracketed(label, false, buf);
    return ui_draw_interactive_chip(frame, area, id, buf[..], UiHitRole.Pill, hits, active, false, disabled, variant, tag, index);
}

fn ui_toggle(
    frame:    loon::Frame&,
    area:     loon::Rect,
    id:       const u8[:],
    label:    const u8[:],
    checked:  bool,
    hits:     UiHitRegistry&,
    focused:  bool = false,
    disabled: bool = false,
    tag:      i32  = 0,
    index:    i32  = 0,
) -> loon::Rect {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 3 && clip.height >= 1 else { return loon::Rect { .. }; }
    let box_s = if checked { "[x]" } else { "[ ]" };
    var txt: u8[..256] = [];
    txt.append(box_s);
    if label.len > 0 {
        txt.push(' ');
        txt.append(label[..min(label.len, 250)]);
    }
    let st = if disabled {
        g_ui_styles.surface_dim
    } else if focused {
        g_ui_styles.sel_row
    } else if checked {
        g_ui_styles.surface_ok
    } else {
        g_ui_styles.surface
    };
    let draw_w = min(clip.width, max(3, loon::text_width(txt[..]) as i32));
    let rect = loon::Rect { clip.x, clip.y, draw_w, 1 };
    var fit: u8[..256] = [];
    tui_utf8_truncate_dots(txt[..], draw_w, fit);
    loon::fill(frame, rect, st);
    loon::text(frame, rect, rect.x, rect.y, fit[..], st);
    let _ = hits.add(rect, id, UiHitRole.Toggle, tag, index, !disabled);
    return rect;
}

fn ui_utf8_byte_at_col(src: const u8[:], target_col: i64) -> i64 {
    guard target_col > 0 && src.len > 0 else { return 0; }
    var at:  i64 = 0;
    var col: i64 = 0;
    let n = src.len;
    while at < n && col < target_col {
        let next_at, w = tui_utf8_next_grapheme(src, at);
        col += w;
        at = next_at;
    }
    return at;
}

fn ui_draw_masked_value(
    frame:       loon::Frame&,
    field:       loon::Rect,
    value:       const u8[:],
    caret:       i64,
    focused:     bool,
    disabled:    bool,
    placeholder: const u8[:],
    has_saved:   bool,
    style:       loon::Style,
) {
    loon::fill(frame, field, style);
    let n = value.len;
    if n == 0 {
        let ph = if has_saved && placeholder.len == 0 { "**** (saved)" } else { placeholder };
        if ph.len > 0 {
            var ph_fit: u8[..256] = [];
            tui_utf8_truncate_dots(ph, field.width, ph_fit);
            let ph_st = if focused && !disabled { style } else { g_ui_styles.surface_dim };
            loon::text(frame, field, field.x, field.y, ph_fit[..], ph_st);
        }
        if focused && !disabled { loon::set_cursor(frame, field.x, field.y); }
        return;
    }

    let safe_caret = clamp(caret, 0, n);
    var at:      i64 = 0;
    var caret_g: i64 = 0;
    while at < safe_caret {
        let next_at, _ = tui_utf8_next_grapheme(value, at);
        at = next_at;
        caret_g += 1;
    }
    let off_g = max(0, caret_g - field.width + 1);
    var start_b: i64 = 0;
    var skip_g:  i64 = 0;
    while start_b < n && skip_g < off_g {
        let next_b, _ = tui_utf8_next_grapheme(value, start_b);
        start_b = next_b;
        skip_g += 1;
    }
    loon::masked_text(frame, field, value[start_b..], "*", style);
    if focused && !disabled {
        let cx = field.x + ((caret_g - off_g) as i32);
        loon::set_cursor(frame, clamp(cx, field.x, field.x + field.width - 1), field.y);
    }
}

fn ui_draw_plain_value(
    frame:       loon::Frame&,
    field:       loon::Rect,
    value:       const u8[:],
    caret:       i64,
    focused:     bool,
    disabled:    bool,
    placeholder: const u8[:],
    style:       loon::Style,
) {
    loon::fill(frame, field, style);
    if value.len == 0 {
        if placeholder.len > 0 {
            var ph_fit: u8[..256] = [];
            tui_utf8_truncate_dots(placeholder, field.width, ph_fit);
            let ph_st = if focused && !disabled { style } else { g_ui_styles.surface_dim };
            loon::text(frame, field, field.x, field.y, ph_fit[..], ph_st);
        }
        if focused && !disabled { loon::set_cursor(frame, field.x, field.y); }
        return;
    }
    let safe_caret = clamp(caret, 0, value.len);
    let caret_col = tui_utf8_display_width(value[..safe_caret]);
    let off_col = max(0, caret_col - field.width + 1);
    let start_b = ui_utf8_byte_at_col(value, off_col);
    let end_b, _ = tui_utf8_fit_prefix(value, start_b, field.width);
    if end_b > start_b {
        loon::text(frame, field, field.x, field.y, value[start_b..end_b], style);
    }
    if focused && !disabled {
        let cx = field.x + ((caret_col - off_col) as i32);
        loon::set_cursor(frame, clamp(cx, field.x, field.x + field.width - 1), field.y);
    }
}

fn ui_join_colon(src: const u8[:], out: u8[..128]&) {
    out.clear();
    let take = min(src.len, 126);
    if take > 0 { out.append(src[..take]); }
    out.push(':');
}

fn ui_split_input_label(
    frame:   loon::Frame&,
    clip:    loon::Rect,
    label:   const u8[:],
    focused: bool,
) -> loon::Rect {
    if label.len == 0 || clip.width < 12 { return clip; }
    let lw = min(max(4, (loon::text_width(label) as i32) + 2), clip.width / 2);
    var lbl_colon: u8[..128] = [];
    ui_join_colon(label, lbl_colon);
    var lbl_fit: u8[..128] = [];
    tui_utf8_truncate_dots(lbl_colon[..], lw - 1, lbl_fit);
    let lbl_st = if focused { g_ui_styles.surface_accent } else { g_ui_styles.surface_dim };
    loon::text(frame, loon::Rect { clip.x, clip.y, lw, 1 }, clip.x, clip.y, lbl_fit[..], lbl_st);
    return loon::Rect { clip.x + lw, clip.y, max(1, clip.width - lw), 1 };
}

fn ui_input_field_style(focused: bool, disabled: bool) -> loon::Style {
    if disabled { return g_ui_styles.surface_dim; }
    if focused { return g_ui_styles.sel_row; }
    return loon::Style { fg: g_ui_styles.surface.fg, bg: g_ui_styles.deck.bg, .. };
}

fn ui_text_input_value(
    frame:       loon::Frame&,
    area:        loon::Rect,
    id:          const u8[:],
    value:       const u8[:],
    caret:       i64,
    focused:     bool,
    hits:        UiHitRegistry&,
    placeholder: const u8[:] = "",
    label:       const u8[:] = "",
    disabled:    bool        = false,
    tag:         i32         = 0,
) -> loon::Rect {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 2 && clip.height >= 1 else { return loon::Rect { .. }; }
    let row = loon::Rect { clip.x, clip.y, clip.width, 1 };
    let field = ui_split_input_label(frame, row, label, focused && !disabled);
    let st = ui_input_field_style(focused, disabled);
    ui_draw_plain_value(frame, field, value, caret, focused, disabled, placeholder, st);
    let _ = hits.add(field, id, UiHitRole.Input, tag, 0, !disabled);
    return field;
}

fn ui_secret_input_value(
    frame:       loon::Frame&,
    area:        loon::Rect,
    id:          const u8[:],
    value:       const u8[:],
    caret:       i64,
    focused:     bool,
    hits:        UiHitRegistry&,
    placeholder: const u8[:] = "",
    label:       const u8[:] = "",
    has_saved:   bool        = false,
    disabled:    bool        = false,
    tag:         i32         = 0,
) -> loon::Rect {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 2 && clip.height >= 1 else { return loon::Rect { .. }; }
    let row = loon::Rect { clip.x, clip.y, clip.width, 1 };
    let field = ui_split_input_label(frame, row, label, focused && !disabled);
    let st = ui_input_field_style(focused, disabled);
    ui_draw_masked_value(frame, field, value, caret, focused, disabled, placeholder, has_saved, st);
    let _ = hits.add(field, id, UiHitRole.Input, tag, 0, !disabled);
    return field;
}

fn ui_text_input(
    frame:       loon::Frame&,
    area:        loon::Rect,
    id:          const u8[:],
    editor:      const loon::Editor&,
    focused:     bool,
    hits:        UiHitRegistry&,
    placeholder: const u8[:] = "",
    label:       const u8[:] = "",
    disabled:    bool        = false,
    tag:         i32         = 0,
) -> loon::Rect {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 2 && clip.height >= 1 else { return loon::Rect { .. }; }
    let row = loon::Rect { clip.x, clip.y, clip.width, 1 };
    let field = ui_split_input_label(frame, row, label, focused && !disabled);
    let st = ui_input_field_style(focused, disabled);
    let ph_st = if focused && !disabled { st } else { loon::Style { fg: g_ui_styles.surface_dim.fg, bg: st.bg, .. } };
    loon::fill(frame, field, st);
    loon::editor_draw(frame, field, editor, loon::EditorOptions {
        multiline:         false,
        placeholder:       placeholder,
        masked:            false,
        focused:           focused && !disabled,
        style:             st,
        placeholder_style: ph_st,
        ..
    });
    let _ = hits.add(field, id, UiHitRole.Input, tag, 0, !disabled);
    return field;
}

fn ui_secret_input(
    frame:       loon::Frame&,
    area:        loon::Rect,
    id:          const u8[:],
    editor:      const loon::Editor&,
    focused:     bool,
    hits:        UiHitRegistry&,
    placeholder: const u8[:] = "",
    label:       const u8[:] = "",
    has_saved:   bool        = false,
    disabled:    bool        = false,
    tag:         i32         = 0,
) -> loon::Rect {
    return ui_secret_input_value(frame, area, id, editor.value[..], editor.caret, focused, hits, placeholder, label, has_saved, disabled, tag);
}

fn ui_badge(
    frame:   loon::Frame&,
    area:    loon::Rect,
    label:   const u8[:],
    variant: const u8[:] = "accent",
) -> i32 {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 2 && clip.height >= 1 && label.len > 0 else { return 0; }
    var txt: u8[..128] = [];
    let padded = clip.width >= (loon::text_width(label) as i32) + 2;
    if padded { txt.push(' '); }
    txt.append(label[..min(label.len, 125)]);
    if padded { txt.push(' '); }
    let draw_w = min(clip.width, max(1, loon::text_width(txt[..]) as i32));
    let st = ui_style_for_variant(variant, true);
    var fit: u8[..128] = [];
    tui_utf8_truncate_dots(txt[..], draw_w, fit);
    let r = loon::Rect { clip.x, clip.y, draw_w, 1 };
    loon::fill(frame, r, st);
    loon::text(frame, r, r.x, r.y, fit[..], st);
    return draw_w;
}

fn ui_kv_row(
    frame:      loon::Frame&,
    area:       loon::Rect,
    key:        const u8[:],
    value:      const u8[:],
    key_width:  i32         = 0,
    variant:    const u8[:] = "",
    on_surface: bool        = true,
) {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 4 && clip.height >= 1 else { return; }

    let key_cols = loon::text_width(key) as i32;
    let kw = if key_width > 0 {
        clamp(key_width, 3, max(3, clip.width - 2))
    } else {
        clamp(key_cols + 2, 4, max(4, clip.width / 2))
    };
    let k_st = if on_surface { g_ui_styles.surface_dim } else { g_ui_styles.dim };
    let v_st = ui_style_for_variant(variant, on_surface);

    var k_colon: u8[..128] = [];
    ui_join_colon(key, k_colon);
    var k_fit: u8[..128] = [];
    tui_utf8_truncate_dots(k_colon[..], max(1, kw - 1), k_fit);
    loon::text(frame, loon::Rect { clip.x, clip.y, kw, 1 }, clip.x, clip.y, k_fit[..], k_st);

    let vx = clip.x + kw;
    let vw = clip.width - kw;
    if vw > 0 {
        var v_fit: u8[..256] = [];
        tui_utf8_truncate_dots(value, vw, v_fit);
        loon::text(frame, loon::Rect { vx, clip.y, vw, 1 }, vx, clip.y, v_fit[..], v_st);
    }
}

fn ui_select(
    frame:    loon::Frame&,
    area:     loon::Rect,
    id:       const u8[:],
    label:    const u8[:],
    value:    const u8[:],
    hits:     UiHitRegistry&,
    focused:  bool        = false,
    disabled: bool        = false,
    variant:  const u8[:] = "accent",
    tag:      i32         = 0,
) -> loon::Rect {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 4 && clip.height >= 1 else { return loon::Rect { .. }; }
    let row = loon::Rect { clip.x, clip.y, clip.width, 1 };
    let field = ui_split_input_label(frame, row, label, focused && !disabled);
    let shown = if value.len > 0 { value } else { "--" };
    var pill: u8[..256] = [];
    pill.append("< ");
    pill.append(shown[..min(shown.len, 250)]);
    pill.append(" >");
    return ui_draw_interactive_chip(frame, field, id, pill[..], UiHitRole.Select, hits, false, focused, disabled, variant, tag, 0);
}

fn ui_progress(
    frame:    loon::Frame&,
    area:     loon::Rect,
    fraction: f64,
    label:    const u8[:] = "",
    variant:  const u8[:] = "accent",
) {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 4 && clip.height >= 1 else { return; }
    loon::line_gauge(frame, loon::Rect { clip.x, clip.y, clip.width, 1 }, fraction, loon::LineGauge {
        style:    g_ui_styles.surface,
        filled:   ui_style_for_variant(variant, true),
        unfilled: g_ui_styles.surface_dim,
        label:    label,
        ..
    });
}

fn ui_slider(
    frame:    loon::Frame&,
    area:     loon::Rect,
    id:       const u8[:],
    label:    const u8[:],
    val:      f64,
    min_v:    f64,
    max_v:    f64,
    hits:     UiHitRegistry&,
    focused:  bool        = false,
    disabled: bool        = false,
    variant:  const u8[:] = "accent",
    tag:      i32         = 0,
) -> loon::Rect {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 6 && clip.height >= 1 else { return loon::Rect { .. }; }
    let row = loon::Rect { clip.x, clip.y, clip.width, 1 };
    let track = ui_split_input_label(frame, row, label, focused && !disabled);
    let span = max_v - min_v;
    let norm = if span > 1e-9 { clamp((val - min_v) / span, 0.0, 1.0) } else { 0.0 };
    var num_s: u8[..32] = [];
    format_flt(num_s, val, 1);
    let fill_st = if disabled {
        g_ui_styles.surface_dim
    } else if focused {
        g_ui_styles.sel_row
    } else {
        ui_style_for_variant(variant, true)
    };
    loon::line_gauge(frame, track, norm, loon::LineGauge {
        style:    g_ui_styles.surface,
        filled:   fill_st,
        unfilled: g_ui_styles.surface_dim,
        label:    num_s[..],
        ..
    });
    let _ = hits.add(track, id, UiHitRole.Slider, tag, 0, !disabled);
    return track;
}

enum UiDividerTone {
    Deck,
    Surface,
    Focused,
}

fn ui_divider(frame: loon::Frame&, area: loon::Rect, label: const u8[:] = "", tone: UiDividerTone = UiDividerTone.Surface) {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 1 && clip.height >= 1 else { return; }
    let rule_st = match tone {
        Deck => g_ui_styles.border_idle,
        Surface => g_ui_styles.surface_dim,
        Focused => g_ui_styles.surface_accent,
    };
    let lbl_st = match tone {
        Deck => g_ui_styles.border_idle,
        Surface => g_ui_styles.surface_dim,
        Focused => g_ui_styles.border_active,
    };
    var rule: u8[..1024] = [];
    let cols = min(clip.width, 340);
    for _ in cols { rule.append("─"); }
    loon::text(frame, loon::Rect { clip.x, clip.y, clip.width, 1 }, clip.x, clip.y, rule[..], rule_st);
    if label.len > 0 && clip.width >= 6 {
        var fit: u8[..128] = [];
        tui_utf8_truncate_dots(label, clip.width - 4, fit);
        var tag: u8[..132] = [];
        tag.push(' ');
        tag.append(fit[..]);
        tag.push(' ');
        let tw = loon::text_width(tag[..]) as i32;
        let tx = clip.x + max(0, (clip.width - tw) / 2);
        loon::text(frame, loon::Rect { clip.x, clip.y, clip.width, 1 }, tx, clip.y, tag[..], lbl_st);
    }
}

enum UiTransportBackdrop {
    Surface,
    Deck,
    Transparent,
}

struct UiTransportState {
    playing:     bool = false,
    paused:      bool = false,
    shuffle:     bool = false,
    repeat_mode: u8   = 0, // 0=Off, 1=Track/One, 2=All/Context
    can_prev:    bool = true,
    can_play:    bool = true,
    can_next:    bool = true,
    can_shuffle: bool = true,
    can_repeat:  bool = true,
}

// Draws a Spotify-style centered transport bar:
// `[Shuffle]  [|< Prev]  [|> Play / || Pause]  [Next >|]  [Repeat]`
// registering each button hitbox in `hits` under `transport_{shuffle,prev,play,next,repeat}`.
fn ui_transport_bar(
    frame:    loon::Frame&,
    area:     loon::Rect,
    state:    const UiTransportState&,
    hits:     UiHitRegistry&,
    backdrop: UiTransportBackdrop = UiTransportBackdrop.Surface,
) -> loon::Rect {
    tui_theme_ensure_init();
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 16 && clip.height >= 1 else { return loon::Rect { .. }; }

    let row = loon::Rect { clip.x, clip.y, clip.width, 1 };
    match backdrop {
        Surface => { loon::fill(frame, row, g_ui_styles.surface); },
        Deck => { loon::fill(frame, row, g_ui_styles.deck); },
        Transparent => {},
    }

    let compact = clip.width < 58;
    let gap: i32 = if compact { 1 } else { 2 };

    let lbl_shuf = if compact { "[Shuf]" } else { "[Shuffle]" };
    let lbl_prev = if compact { "[|<]" } else { "[|< Prev]" };
    let lbl_play = if state.playing && !state.paused {
        if compact { "[||]" } else { "[|| Pause]" }
    } else {
        if compact { "[|>]" } else { "[|> Play]" }
    };
    let lbl_next = if compact { "[>|]" } else { "[Next >|]" };
    let lbl_rep = if state.repeat_mode == 1 {
        if compact { "[Rep:1]" } else { "[Repeat:1]" }
    } else if state.repeat_mode == 2 {
        if compact { "[Rep:A]" } else { "[Repeat:All]" }
    } else {
        if compact { "[Rep]" } else { "[Repeat]" }
    };

    let labels:  const u8[:][5] = [lbl_shuf, lbl_prev, lbl_play, lbl_next, lbl_rep];
    let ids:     const u8[:][5] = ["transport_shuffle", "transport_prev", "transport_play", "transport_next", "transport_repeat"];
    let enabled: bool[5]        = [state.can_shuffle, state.can_prev, state.can_play, state.can_next, state.can_repeat];

    var widths:  i32[5] = [0; 5];
    var total_w: i32    = 0;
    for i in 5 {
        widths[i] = loon::text_width(labels[i]) as i32;
        total_w += widths[i];
        if i < 4 { total_w += gap; }
    }

    var x = clip.x + max(0, (clip.width - total_w) / 2);
    let bar_rect = loon::Rect { x, clip.y, min(clip.width, total_w), 1 };
    let right_lim = clip.x + clip.width;

    for i in 5 {
        if x >= right_lim { break; }
        let draw_w = min(widths[i], right_lim - x);
        let btn_r = loon::Rect { x, clip.y, draw_w, 1 };
        let st = if !enabled[i] {
            g_ui_styles.surface_dim
        } else if i == 2 {
            if state.playing && !state.paused { g_ui_styles.surface_accent } else { g_ui_styles.sel_row }
        } else if i == 0 {
            if state.shuffle { g_ui_styles.surface_ok } else { g_ui_styles.surface }
        } else if i == 4 {
            if state.repeat_mode != 0 { g_ui_styles.surface_ok } else { g_ui_styles.surface }
        } else {
            g_ui_styles.surface_accent
        };
        loon::fill(frame, btn_r, st);
        loon::text(frame, btn_r, btn_r.x, btn_r.y, labels[i], st);
        let _ = hits.add(btn_r, ids[i], UiHitRole.Transport, 0, i as! i32, enabled[i]);
        x += widths[i] + gap;
    }
    return bar_rect;
}

const UI_STATE_SLOT_CAP:       i64 = 32;
const UI_DEFAULT_SLIDER_STEPS: f64 = 20.0;

// Per-node interactive state slot inside `UiNodeState`.
struct UiControlSlot {
    id:            u8[64]                 = [0; 64],
    id_len:        u8                     = 0,
    kind:          kometa_ipc::UiNodeKind = kometa_ipc::UiNodeKind.Text,
    text:          u8[256]                = [0; 256],
    text_len:      u16                    = 0,
    caret:         i64                    = 0,
    checked:       bool                   = false,
    selected_idx:  i64                    = 0,
    scroll_offset: i64                    = 0,
    num_val:       f64                    = 0.0,
    dirty:         bool                   = false,
}

// Flat POD interactive state for declarative `UiTree` controls (focus, input text/caret,
// toggles, selects, sliders, and scrollable menus). Safe to embed inside `TuiModel`.
struct UiNodeState {
    focus_id:        u8[64]            = [0; 64],
    focus_id_len:    u8                = 0,
    pane_focused:    bool              = true,
    synced_revision: u64               = 0,
    has_synced:      bool              = false,
    slots:           UiControlSlot[32] = [UiControlSlot { .. }; 32],
    slot_count:      i64               = 0,
}

// Action payload emitted by `ui_tree_handle_event` when a user activates a `UiNode`.
struct UiActionPayload {
    triggered:     bool    = false,
    node_id:       u8[64]  = [0; 64],
    node_id_len:   u8      = 0,
    action_id:     u8[64]  = [0; 64],
    action_id_len: u8      = 0,
    value:         u8[256] = [0; 256],
    value_len:     u16     = 0,
    num_value:     f64     = 0.0,
    checked:       bool    = false,
    selected_idx:  i64     = -1,
}

fn action_id_str(a: const UiActionPayload&) -> const u8[:] {
    return kometa_ipc::ipc_text(a.action_id[..], a.action_id_len);
}

fn node_id_str(a: const UiActionPayload&) -> const u8[:] {
    return kometa_ipc::ipc_text(a.node_id[..], a.node_id_len);
}

fn value_str(a: const UiActionPayload&) -> const u8[:] {
    return kometa_ipc::ipc_text(a.value[..], a.value_len);
}

// Converts a triggered `UiActionPayload` into a `/ws/plugin` `HostUiActionMsg`.
fn to_host_msg(a: const UiActionPayload&) -> kometa_ipc::HostUiActionMsg {
    var out = kometa_ipc::HostUiActionMsg { .. };
    let nid = a.node_id_str();
    let aid = a.action_id_str();
    let wire_id = if nid.len > 0 { nid } else { aid };
    kometa_ipc::ipc_set_text8(out.id[..], out.id_len, wire_id);
    kometa_ipc::ipc_set_text8(out.action[..], out.action_len, aid);
    kometa_ipc::ipc_set_text16(out.value[..], out.value_len, a.value_str());
    return out;
}

fn reset(st: UiNodeState&) {
    st = UiNodeState { .. };
}

fn focused_id(st: const UiNodeState&) -> const u8[:] {
    return kometa_ipc::ipc_text(st.focus_id[..], st.focus_id_len);
}

fn set_focus(st: UiNodeState&, id: const u8[:]) {
    kometa_ipc::ipc_set_text8(st.focus_id[..], st.focus_id_len, id);
}

fn find_slot(st: const UiNodeState&, id: const u8[:]) -> i64 {
    guard id.len > 0 else { return -1; }
    let n = clamp(st.slot_count, 0, UI_STATE_SLOT_CAP);
    for i in n {
        if kometa_ipc::ipc_text(st.slots[i].id[..], st.slots[i].id_len) == id {
            return i;
        }
    }
    return -1;
}

fn ensure_slot(st: UiNodeState&, id: const u8[:], kind: kometa_ipc::UiNodeKind) -> i64 {
    let existing = st.find_slot(id);
    if existing >= 0 { return existing; }
    guard id.len > 0 && st.slot_count < UI_STATE_SLOT_CAP else { return -1; }
    let idx = st.slot_count;
    st.slots[idx] = UiControlSlot { kind: kind, .. };
    kometa_ipc::ipc_set_text8(st.slots[idx].id[..], st.slots[idx].id_len, id);
    st.slot_count += 1;
    return idx;
}

fn input_text(st: const UiNodeState&, id: const u8[:]) -> const u8[:] {
    let idx = st.find_slot(id);
    if idx < 0 { return ""; }
    return kometa_ipc::ipc_text(st.slots[idx].text[..], st.slots[idx].text_len);
}

fn ui_parse_f64(s: const u8[:]) -> f64, bool {
    guard s.len > 0 else { return 0.0, false; }
    var i: i64 = 0;
    var neg = false;
    if s[0] == '-' {
        neg = true;
        i = 1;
    } else if s[0] == '+' {
        i = 1;
    }
    let n = s.len;
    guard i < n else { return 0.0, false; }

    var int_part:   f64 = 0.0;
    var frac_part:  f64 = 0.0;
    var frac_scale: f64 = 1.0;
    var seen_dot = false;
    var digits: i64 = 0;
    while i < n {
        let ch = s[i];
        if ch >= '0' && ch <= '9' {
            let d = (ch - '0') as f64;
            if !seen_dot {
                int_part = int_part * 10.0 + d;
            } else {
                frac_scale *= 10.0;
                frac_part += d / frac_scale;
            }
            digits += 1;
        } else if ch == '.' && !seen_dot {
            seen_dot = true;
        } else {
            return 0.0, false;
        }
        i += 1;
    }
    guard digits > 0 else { return 0.0, false; }
    let v = int_part + frac_part;
    return if neg { -v } else { v }, true;
}

fn ui_encode_utf8(cp: i64, out: u8[..4]&) {
    out.clear();
    if cp < 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) { return; }
    if cp < 0x80 {
        out.push(cp as! u8);
    } else if cp < 0x800 {
        out.push((0xC0 | (cp >> 6)) as! u8);
        out.push((0x80 | (cp & 0x3F)) as! u8);
    } else if cp < 0x10000 {
        out.push((0xE0 | (cp >> 12)) as! u8);
        out.push((0x80 | ((cp >> 6) & 0x3F)) as! u8);
        out.push((0x80 | (cp & 0x3F)) as! u8);
    } else {
        out.push((0xF0 | (cp >> 18)) as! u8);
        out.push((0x80 | ((cp >> 12) & 0x3F)) as! u8);
        out.push((0x80 | ((cp >> 6) & 0x3F)) as! u8);
        out.push((0x80 | (cp & 0x3F)) as! u8);
    }
}

fn ui_node_effective_id(tree: const kometa_ipc::UiTree&, idx: i64, out: u8[..64]&) {
    out.clear();
    let nid = tree.node_id(idx);
    if nid.len > 0 {
        out.append(nid[..min(nid.len, 64)]);
        return;
    }
    let act = tree.node_action(idx);
    if act.len > 0 {
        out.append(act[..min(act.len, 64)]);
        return;
    }
    out.append("node:");
    format_uint(out, max(0, idx) as u64, 10, 0, ' ');
}

fn ui_node_effective_action(tree: const kometa_ipc::UiTree&, idx: i64, out: u8[..64]&) {
    out.clear();
    let act = tree.node_action(idx);
    if act.len > 0 {
        out.append(act[..min(act.len, 64)]);
        return;
    }
    ui_node_effective_id(tree, idx, out);
}

fn ui_node_is_focusable(n: const kometa_ipc::UiNode&) -> bool {
    return match n.kind {
        Button, Toggle, Select, Input, Slider, Menu => !n.disabled,
        _ => false,
    };
}

fn ui_node_slider_bounds(n: const kometa_ipc::UiNode&) -> f64, f64, f64 {
    var lo = if n.has_min { n.min_val } else { 0.0 };
    var hi = if n.has_max { n.max_val } else { 100.0 };
    if hi < lo {
        let tmp = lo;
        lo = hi;
        hi = tmp;
    }
    let step = if n.has_step && n.step_val > 0.0 {
        n.step_val
    } else if hi > lo {
        (hi - lo) / UI_DEFAULT_SLIDER_STEPS
    } else {
        1.0
    };
    return lo, hi, step;
}

fn ui_node_slider_initial(tree: const kometa_ipc::UiTree&, idx: i64, min_v: f64, max_v: f64) -> f64 {
    let n .= tree.nodes[idx];
    if n.has_num_value {
        return clamp(n.num_value, min_v, max_v);
    }
    let v, ok = ui_parse_f64(tree.node_value(idx));
    if ok { return clamp(v, min_v, max_v); }
    return min_v;
}

fn sync_tree(st: UiNodeState&, tree: const kometa_ipc::UiTree&, revision: u64 = 0) {
    let rev_changed = !st.has_synced || revision != st.synced_revision;
    let ncnt = clamp(tree.node_count, 0, kometa_ipc::UI_MAX_NODES);
    let cur_focus = st.focused_id();

    var eff_id: u8[..64] = [];
    for idx in ncnt {
        let n .= tree.nodes[idx];
        let needs_slot = match n.kind {
            Toggle, Select, Input, Slider, Menu => true,
            _ => false,
        };
        if !needs_slot { continue; }

        ui_node_effective_id(tree, idx, eff_id);
        let si = st.ensure_slot(eff_id[..], n.kind);
        if si < 0 { continue; }
        let is_new = st.slots[si].dirty == false && st.slots[si].text_len == 0 && !st.has_synced;
        if !rev_changed && st.has_synced && st.slots[si].kind == n.kind && !is_new {
            continue;
        }
        let keep_focus_edit = n.kind == kometa_ipc::UiNodeKind.Input
            && st.slots[si].dirty
            && cur_focus == eff_id[..];
        if keep_focus_edit { continue; }

        st.slots[si].kind = n.kind;
        st.slots[si].dirty = false;
        match n.kind {
            Toggle => {
                st.slots[si].checked = n.checked;
            },
            Select, Menu => {
                let oc = if n.option_count > 0 { n.option_count as i64 } else { n.child_count as i64 };
                st.slots[si].selected_idx = if oc > 0 { clamp(n.selected, 0, oc - 1) } else { 0 };
            },
            Input => {
                let val = tree.node_value(idx);
                kometa_ipc::ipc_set_text16(st.slots[si].text[..], st.slots[si].text_len, val);
                st.slots[si].caret = st.slots[si].text_len;
            },
            Slider => {
                let lo, hi, _ = ui_node_slider_bounds(n);
                st.slots[si].num_val = ui_node_slider_initial(tree, idx, lo, hi);
            },
            _ => {},
        }
    }

    if st.focus_id_len == 0 {
        for idx in ncnt {
            if ui_node_is_focusable(tree.nodes[idx]) {
                ui_node_effective_id(tree, idx, eff_id);
                st.set_focus(eff_id[..]);
                break;
            }
        }
    }
    st.synced_revision = revision;
    st.has_synced = true;
}

fn ui_buf_insert_clean(buf: u8[256]&, len: u16&, caret: i64&, src: const u8[:]) -> bool {
    guard src.len > 0 else { return false; }
    let cur_len = clamp(len as i64, 0, 256);
    let c_pos = caret;
    let ins_at = clamp(c_pos, 0, cur_len);
    let avail = 256 - cur_len;
    guard avail > 0 else { return false; }

    let n = src.len;
    var clean:     u8[..256] = [];
    var at:        i64       = 0;
    var clean_len: i64       = 0;
    while at < n && clean_len < avail {
        let next_at, _ = tui_utf8_next_grapheme(src, at);
        let b0 = src[at];
        if b0 >= 32 && b0 != 127 {
            let gl = next_at - at;
            if gl <= avail - clean_len {
                clean.append(src[at..next_at]);
                clean_len += gl;
            } else {
                break;
            }
        }
        at = next_at;
    }
    guard clean.len > 0 else { return false; }

    let add = clean.len;
    let tail_len = cur_len - ins_at;
    for rev in tail_len {
        let p = cur_len - 1 - rev;
        buf[p + add] = buf[p];
    }
    for i in add {
        buf[ins_at + i] = clean[i];
    }
    len = (cur_len + add) as! u16;
    caret = ins_at + add;
    return true;
}

fn ui_buf_prev_grapheme(src: const u8[:], at: i64) -> i64 {
    let target = clamp(at, 0, src.len);
    var p:    i64 = 0;
    var prev: i64 = 0;
    while p < target {
        prev = p;
        let np, _ = tui_utf8_next_grapheme(src, p);
        p = np;
    }
    return prev;
}

fn ui_buf_erase(buf: u8[256]&, len: u16&, caret: i64&, start: i64, end: i64) -> bool {
    let cur_len = clamp(len as i64, 0, 256);
    let s = clamp(start, 0, cur_len);
    let e = clamp(end, s, cur_len);
    guard e > s else { return false; }
    let span = e - s;
    for i in e..cur_len {
        buf[i - span] = buf[i];
    }
    len = (cur_len - span) as! u16;
    caret = s;
    return true;
}

fn ui_buf_edit_handle(
    buf:           u8[256]&,
    len:           u16&,
    caret:         i64&,
    event:         loon_terminal::Event,
    paste_payload: const u8[:] = "",
) -> bool {
    if event == loon_terminal::Event.Paste {
        return ui_buf_insert_clean(buf, len, caret, paste_payload);
    }
    let key = match event {
        Key kv => kv.key,
        _ => { return false; },
    };
    if key.action == loon_terminal::KeyAction.Release { return false; }
    let cur_len = clamp(len as i64, 0, 256);
    let cur_slice = buf[..cur_len];
    let c_pos = caret;
    let pos = clamp(c_pos, 0, cur_len);
    let prev = ui_buf_prev_grapheme(cur_slice, pos);
    let next = if pos >= cur_len {
        cur_len
    } else {
        let np, _ = tui_utf8_next_grapheme(cur_slice, pos);
        np
    };
    match key.code {
        Left => {
            caret = prev;
            return true;
        },
        Right => {
            caret = next;
            return true;
        },
        Home => {
            caret = 0;
            return true;
        },
        End => {
            caret = cur_len;
            return true;
        },
        Backspace => {
            return ui_buf_erase(buf, len, caret, prev, pos);
        },
        Delete => {
            return ui_buf_erase(buf, len, caret, pos, next);
        },
        Character => {
            if key.modifiers.control || key.modifiers.alt || key.modifiers.super_key { return false; }
            var cp_bytes: u8[..4] = [];
            ui_encode_utf8(key.scalar, cp_bytes);
            return ui_buf_insert_clean(buf, len, caret, cp_bytes[..]);
        },
        _ => { return false; },
    }
}

// Parses either a `"plugin_ui"` envelope (`{"type":"plugin_ui","id":...,"revision":...,"root":{...}}`)
// or a bare `UiNode` JSON object into `out_tree`.
fn ui_parse_json_tree(
    json_src: const u8[:],
    out_tree: kometa_ipc::UiTree&,
    out_id:   u8[..64]&,
    out_rev:  u64&,
) -> bool {
    out_id.clear();
    out_rev = 0;
    var tmp_id: u8[>..] = [];
    if kometa_ipc::plugin_ui_from_json(json_src, tmp_id, out_rev, out_tree) {
        let take = min(tmp_id.len, 64);
        if take > 0 { out_id.append(tmp_id[..take]); }
        return true;
    }
    out_id.clear();
    out_rev = 0;
    return kometa_ipc::ui_tree_from_json(json_src, out_tree);
}

fn ui_collect_menu_items(
    tree:  const kometa_ipc::UiTree&,
    idx:   i64,
    items: const u8[:][16]&,
) -> i64 {
    let n .= tree.nodes[idx];
    let oc = clamp(n.option_count as i64, 0, kometa_ipc::UI_NODE_MAX_OPTIONS);
    if oc > 0 {
        for i in oc {
            items[i] = tree.node_option(idx, i);
        }
        return oc;
    }
    var cnt: i64 = 0;
    var ch:  i64 = n.first_child;
    while ch >= 0 && ch < tree.node_count && cnt < 16 {
        let lbl = tree.node_label(ch);
        let val = tree.node_value(ch);
        items[cnt] = if lbl.len > 0 { lbl } else { val };
        cnt += 1;
        ch = tree.nodes[ch].next_sibling;
    }
    return cnt;
}

fn ui_text_line_count(s: const u8[:]) -> i32 {
    if s.len == 0 { return 1; }
    var lines: i32 = 1;
    for b in s {
        if b == '\n' { lines += 1; }
    }
    return lines;
}

recursive fn ui_node_preferred_height(
    tree:    const kometa_ipc::UiTree&,
    idx:     i64,
    avail_h: i32,
    depth:   i64,
) -> i32, bool {
    guard idx >= 0 && idx < tree.node_count && depth < kometa_ipc::UI_MAX_DEPTH else {
        return 1, false;
    }
    let n .= tree.nodes[idx];
    match n.kind {
        Window, Col => {
            var sum: i32 = if n.kind == kometa_ipc::UiNodeKind.Window { 2 } else { 0 };
            var has_flex = false;
            var ch:      i64 = n.first_child;
            var guard_n: i64 = 0;
            while ch >= 0 && ch < tree.node_count && guard_n < kometa_ipc::UI_MAX_NODES {
                let ph, fl = ui_node_preferred_height(tree, ch, max(1, avail_h), depth + 1);
                sum += ph;
                if fl { has_flex = true; }
                ch = tree.nodes[ch].next_sibling;
                guard_n += 1;
            }
            return clamp(max(sum, 1), 1, max(1, avail_h)), has_flex;
        },
        Row => {
            var best: i32 = 1;
            var has_flex = false;
            var ch:      i64 = n.first_child;
            var guard_n: i64 = 0;
            while ch >= 0 && ch < tree.node_count && guard_n < UI_ROW_CHILD_CAP {
                let ph, fl = ui_node_preferred_height(tree, ch, max(1, avail_h), depth + 1);
                if ph > best { best = ph; }
                if fl { has_flex = true; }
                ch = tree.nodes[ch].next_sibling;
                guard_n += 1;
            }
            return clamp(best, 1, max(1, avail_h)), has_flex;
        },
        Menu => {
            let cnt = if n.option_count > 0 { n.option_count as i32 } else { n.child_count as i32 };
            return clamp(max(3, cnt), 1, max(1, avail_h)), true;
        },
        Cover => {
            return clamp(6, 2, max(2, avail_h)), true;
        },
        Text => {
            let lbl = tree.node_label(idx);
            let val = tree.node_value(idx);
            let lines = max(ui_text_line_count(lbl), ui_text_line_count(val));
            return clamp(lines, 1, max(1, avail_h)), false;
        },
        _ => { return 1, false; },
    }
}

fn ui_draw_text_node(
    frame:  loon::Frame&,
    rect:   loon::Rect,
    text_s: const u8[:],
    style:  loon::Style,
) {
    let n = text_s.len;
    guard rect.width >= 1 && rect.height >= 1 && n > 0 else { return; }
    var row:   i32       = 0;
    var start: i64       = 0;
    var fit:   u8[..512] = [];
    while row < rect.height && start <= n {
        var end = start;
        while end < n && text_s[end] != '\n' { end += 1; }
        let line = text_s[start..end];
        if line.len > 0 {
            tui_utf8_truncate_dots(line, rect.width, fit);
            loon::text(frame, rect, rect.x, rect.y + row, fit[..], style);
        }
        row += 1;
        if end >= n { break; }
        start = end + 1;
    }
}

recursive fn ui_render_col_children(
    frame:         loon::Frame&,
    area:          loon::Rect,
    tree:          const kometa_ipc::UiTree&,
    parent_idx:    i64,
    depth:         i64,
    state:         UiNodeState&,
    hits:          UiHitRegistry&,
    cover_cache:   CoverArtCache&,
    cover_surface: loon::Surface&,
    on_surface:    bool,
) {
    guard area.width >= 1 && area.height >= 1 else { return; }
    var kids:  i64[128]  = [0; 128];
    var pref:  i32[128]  = [0; 128];
    var flex:  bool[128] = [false; 128];
    var count: i64       = 0;

    var ch: i64 = tree.nodes[parent_idx].first_child;
    while ch >= 0 && ch < tree.node_count && count < kometa_ipc::UI_MAX_NODES {
        kids[count] = ch;
        let ph, fl = ui_node_preferred_height(tree, ch, area.height, depth + 1);
        pref[count] = ph;
        flex[count] = fl;
        count += 1;
        ch = tree.nodes[ch].next_sibling;
    }
    guard count > 0 else { return; }

    var total_pref: i32 = 0;
    var fixed_sum:  i32 = 0;
    var flex_cnt:   i32 = 0;
    for k in count {
        total_pref += pref[k];
        if flex[k] {
            flex_cnt += 1;
        } else {
            fixed_sum += pref[k];
        }
    }

    var heights: i32[128] = [0; 128];
    if total_pref <= area.height {
        let extra = area.height - total_pref;
        let each_extra = if flex_cnt > 0 { extra / flex_cnt } else { 0 };
        var rem_extra = if flex_cnt > 0 { extra % flex_cnt } else { 0 };
        for k in count {
            var h = pref[k];
            if flex[k] {
                h += each_extra;
                if rem_extra > 0 {
                    h += 1;
                    rem_extra -= 1;
                }
            }
            heights[k] = h;
        }
    } else {
        let flex_budget = max(0, area.height - fixed_sum);
        let flex_each = if flex_cnt > 0 { max(1, flex_budget / flex_cnt) } else { 0 };
        var rem_flex = if flex_cnt > 0 && flex_budget >= flex_cnt { flex_budget % flex_cnt } else { 0 };
        var avail = area.height;
        for k in count {
            if avail <= 0 {
                heights[k] = 0;
                continue;
            }
            var h = if flex[k] {
                var fh = flex_each;
                if rem_flex > 0 {
                    fh += 1;
                    rem_flex -= 1;
                }
                fh
            } else {
                pref[k]
            };
            h = min(h, avail);
            heights[k] = h;
            avail -= h;
        }
    }

    var cy = area.y;
    for k in count {
        let ch_h = heights[k];
        if ch_h <= 0 { continue; }
        let cr = loon::Rect { area.x, cy, area.width, ch_h };
        ui_render_node(frame, cr, tree, kids[k], depth + 1, state, hits, cover_cache, cover_surface, on_surface);
        cy += ch_h;
    }
}

recursive fn ui_render_row_children(
    frame:         loon::Frame&,
    area:          loon::Rect,
    tree:          const kometa_ipc::UiTree&,
    parent_idx:    i64,
    depth:         i64,
    state:         UiNodeState&,
    hits:          UiHitRegistry&,
    cover_cache:   CoverArtCache&,
    cover_surface: loon::Surface&,
    on_surface:    bool,
) {
    guard area.width >= 1 && area.height >= 1 else { return; }
    var kids:    i64[32]  = [0; 32];
    var pref_w:  i32[32]  = [0; 32];
    var is_flex: bool[32] = [false; 32];
    var count:   i64      = 0;

    var ch: i64 = tree.nodes[parent_idx].first_child;
    while ch >= 0 && ch < tree.node_count && count < UI_ROW_CHILD_CAP {
        kids[count] = ch;
        count += 1;
        ch = tree.nodes[ch].next_sibling;
    }
    guard count > 0 else { return; }

    let gap: i32 = if area.width >= (count as i32) * 3 { 1 } else { 0 };
    let usable = max(0, area.width - ((count - 1) as i32) * gap);

    var fixed_sum: i32 = 0;
    var flex_cnt:  i32 = 0;
    for k in count {
        let ci = kids[k];
        let cn .= tree.nodes[ci];
        let clbl = tree.node_label(ci);
        let cval = tree.node_value(ci);
        match cn.kind {
            Button => {
                let txt = if clbl.len > 0 { clbl } else { cval };
                pref_w[k] = clamp((loon::text_width(txt) as i32) + 4, 2, max(2, usable));
                is_flex[k] = false;
                fixed_sum += pref_w[k];
            },
            Toggle => {
                let tw = if clbl.len > 0 { 4 + (loon::text_width(clbl) as i32) } else { 3 };
                pref_w[k] = clamp(tw, 3, max(3, usable));
                is_flex[k] = false;
                fixed_sum += pref_w[k];
            },
            Cover => {
                let cw = min(max(6, area.height * 2), max(6, usable / 2));
                pref_w[k] = clamp(cw, 2, max(2, usable));
                is_flex[k] = false;
                fixed_sum += pref_w[k];
            },
            _ => {
                pref_w[k] = 1;
                is_flex[k] = true;
                flex_cnt += 1;
            },
        }
    }

    var widths: i32[32] = [0; 32];
    if flex_cnt > 0 && fixed_sum + flex_cnt <= usable {
        let flex_total = usable - fixed_sum;
        let each = flex_total / flex_cnt;
        var rem = flex_total % flex_cnt;
        for k in count {
            if is_flex[k] {
                var w = each;
                if rem > 0 {
                    w += 1;
                    rem -= 1;
                }
                widths[k] = w;
            } else {
                widths[k] = pref_w[k];
            }
        }
    } else if flex_cnt == 0 && fixed_sum <= usable {
        for k in count {
            widths[k] = pref_w[k];
        }
    } else {
        let eq = max(1, usable / (count as i32));
        var rem_w = usable;
        for k in count {
            let take = min(rem_w, max(1, min(pref_w[k], eq)));
            widths[k] = take;
            rem_w -= take;
        }
    }

    var cx = area.x;
    let right_lim = area.x + area.width;
    for k in count {
        if cx >= right_lim { break; }
        let cw = min(widths[k], right_lim - cx);
        if cw > 0 {
            let cr = loon::Rect { cx, area.y, cw, area.height };
            ui_render_node(frame, cr, tree, kids[k], depth + 1, state, hits, cover_cache, cover_surface, on_surface);
        }
        cx += widths[k] + gap;
    }
}

recursive fn ui_render_node(
    frame:         loon::Frame&,
    rect:          loon::Rect,
    tree:          const kometa_ipc::UiTree&,
    idx:           i64,
    depth:         i64,
    state:         UiNodeState&,
    hits:          UiHitRegistry&,
    cover_cache:   CoverArtCache&,
    cover_surface: loon::Surface&,
    on_surface:    bool,
) {
    guard idx >= 0 && idx < tree.node_count && depth < kometa_ipc::UI_MAX_DEPTH else { return; }
    guard rect.width >= 1 && rect.height >= 1 else { return; }

    let n .= tree.nodes[idx];
    let lbl = tree.node_label(idx);
    let val = tree.node_value(idx);
    let ph = tree.node_placeholder(idx);
    let act = tree.node_action(idx);
    let var_s = kometa_ipc::ui_variant_name(n.variant);

    var eff_id: u8[..64] = [];
    ui_node_effective_id(tree, idx, eff_id);
    let is_focused = state.pane_focused && !n.disabled && state.focused_id() == eff_id[..];
    let si = state.find_slot(eff_id[..]);

    match n.kind {
        Window => {
            let win = ui_window(frame, rect, UiWindowOptions {
                title:      lbl,
                footer:     val,
                focused:    true,
                closable:   act.len > 0,
                close_id:   eff_id[..],
                centered:   false,
                surface_bg: on_surface,
                close_tag:  idx as! i32,
                ..
            }, hits);
            ui_render_col_children(frame, win.inner, tree, idx, depth, state, hits, cover_cache, cover_surface, true);
        },
        Col => {
            ui_render_col_children(frame, rect, tree, idx, depth, state, hits, cover_cache, cover_surface, on_surface);
        },
        Row => {
            ui_render_row_children(frame, rect, tree, idx, depth, state, hits, cover_cache, cover_surface, on_surface);
        },
        Text => {
            let st = ui_style_for_variant(var_s, on_surface);
            if lbl.len > 0 && val.len > 0 {
                var joined: u8[..512] = [];
                joined.append(lbl[..min(lbl.len, 250)]);
                joined.push(' ');
                joined.append(val[..min(val.len, 250)]);
                ui_draw_text_node(frame, rect, joined[..], st);
            } else {
                ui_draw_text_node(frame, rect, if lbl.len > 0 { lbl } else { val }, st);
            }
        },
        Button => {
            let btn_lbl = if lbl.len > 0 { lbl } else if val.len > 0 { val } else { eff_id[..] };
            let _ = ui_button(
                frame,
                rect,
                eff_id[..],
                btn_lbl,
                hits,
                false,
                is_focused,
                n.disabled,
                var_s,
                idx as! i32,
                idx as! i32,
            );
        },
        Toggle => {
            let chk = if si >= 0 { state.slots[si].checked } else { n.checked };
            let _ = ui_toggle(
                frame,
                rect,
                eff_id[..],
                lbl,
                chk,
                hits,
                is_focused,
                n.disabled,
                idx as! i32,
                idx as! i32,
            );
        },
        Select => {
            let sel_i = if si >= 0 { state.slots[si].selected_idx } else { n.selected };
            let opt_s = tree.node_option(idx, sel_i);
            let shown = if opt_s.len > 0 {
                opt_s
            } else if val.len > 0 {
                val
            } else {
                tree.node_option(idx, 0)
            };
            let _ = ui_select(
                frame,
                rect,
                eff_id[..],
                lbl,
                shown,
                hits,
                is_focused,
                n.disabled,
                var_s,
                idx as! i32,
            );
        },
        Input => {
            let cur_txt = if si >= 0 {
                kometa_ipc::ipc_text(state.slots[si].text[..], state.slots[si].text_len)
            } else {
                val
            };
            let cur_caret = if si >= 0 { state.slots[si].caret } else { val.len };
            if n.secret {
                let _ = ui_secret_input_value(
                    frame,
                    rect,
                    eff_id[..],
                    cur_txt,
                    cur_caret,
                    is_focused,
                    hits,
                    ph,
                    lbl,
                    false,
                    n.disabled,
                    idx as! i32,
                );
            } else {
                let _ = ui_text_input_value(
                    frame,
                    rect,
                    eff_id[..],
                    cur_txt,
                    cur_caret,
                    is_focused,
                    hits,
                    ph,
                    lbl,
                    n.disabled,
                    idx as! i32,
                );
            }
        },
        Slider => {
            let lo, hi, _ = ui_node_slider_bounds(n);
            let cur_v = if si >= 0 {
                state.slots[si].num_val
            } else {
                ui_node_slider_initial(tree, idx, lo, hi)
            };
            let _ = ui_slider(
                frame,
                rect,
                eff_id[..],
                lbl,
                cur_v,
                lo,
                hi,
                hits,
                is_focused,
                n.disabled,
                var_s,
                idx as! i32,
            );
        },
        Progress => {
            var frac: f64 = 0.0;
            if n.has_num_value {
                let lo = if n.has_min { n.min_val } else { 0.0 };
                let hi = if n.has_max {
                    n.max_val
                } else if n.num_value > 1.0 {
                    100.0
                } else {
                    1.0
                };
                frac = if hi > lo { (n.num_value - lo) / (hi - lo) } else { 0.0 };
            } else if val.len > 0 {
                let parsed, ok_p = ui_parse_f64(val);
                if ok_p {
                    frac = if parsed > 1.0 { parsed / 100.0 } else { parsed };
                }
            }
            let p_lbl = if lbl.len > 0 { lbl } else { val };
            ui_progress(frame, rect, clamp(frac, 0.0, 1.0), p_lbl, var_s);
        },
        Kv => {
            ui_kv_row(frame, rect, lbl, val, 0, var_s, on_surface);
        },
        Cover => {
            if val.len > 0 {
                let cur_uri = kometa_ipc::ipc_text(cover_cache.uri[..], cover_cache.uri_len);
                if cur_uri != val {
                    let _ = tui_cover_ensure_loaded(cover_cache, val, COVER_MAX_DIM, COVER_MAX_DIM);
                }
            }
            tui_cover_draw_from_cache(frame, rect, cover_cache, false, 0, cover_surface);
        },
        Divider => {
            ui_divider(frame, rect, lbl, if on_surface { UiDividerTone.Surface } else { UiDividerTone.Deck });
        },
        Menu => {
            var items: const u8[:][16] = [""; 16];
            let cnt = ui_collect_menu_items(tree, idx, items);
            var ms = UiMenuState { .. };
            if si >= 0 {
                ms.list.selected = state.slots[si].selected_idx;
                ms.list.offset = state.slots[si].scroll_offset;
            } else {
                ms.list.selected = max(0, n.selected);
            }
            ui_menu(frame, rect, items[..cnt], ms, hits, UiMenuOptions {
                focused:    is_focused,
                id_prefix:  eff_id[..],
                surface_bg: on_surface,
                tag:        idx as! i32,
                ..
            });
            if si >= 0 {
                state.slots[si].selected_idx = ms.list.selected;
                state.slots[si].scroll_offset = ms.list.offset;
            }
        },
    }
}

// Renders a pre-parsed `kometa_ipc::UiTree` into `area`, registering hitboxes in `hits`.
fn ui_render_tree(
    frame:         loon::Frame&,
    area:          loon::Rect,
    tree:          const kometa_ipc::UiTree&,
    state:         UiNodeState&,
    hits:          UiHitRegistry&,
    cover_cache:   CoverArtCache&,
    cover_surface: loon::Surface&,
    on_surface:    bool = true,
    revision:      u64  = 0,
) -> bool {
    tui_theme_ensure_init();
    guard tree.root_idx >= 0 && tree.root_idx < tree.node_count else { return false; }
    state.sync_tree(tree, revision);
    let clip = loon::intersect(frame.area, area);
    guard clip.width >= 1 && clip.height >= 1 else { return false; }
    ui_render_node(frame, clip, tree, tree.root_idx, 0, state, hits, cover_cache, cover_surface, on_surface);
    return true;
}

struct UiTreeHeader {
    pid: u8[..64] = [],
    rev: u64      = 0,
}

// Parses a `"plugin_ui"` envelope or bare `UiNode` JSON payload and renders it into `area`.
fn ui_render_ui_json(
    frame:         loon::Frame&,
    area:          loon::Rect,
    json_src:      const u8[:],
    state:         UiNodeState&,
    hits:          UiHitRegistry&,
    cover_cache:   CoverArtCache&,
    cover_surface: loon::Surface&,
    on_surface:    bool = true,
) -> bool {
    var tree = kometa_ipc::UiTree { .. };
    var hdr = UiTreeHeader {};
    guard ui_parse_json_tree(json_src, tree, hdr.pid, hdr.rev) else { return false; }
    return ui_render_tree(frame, area, tree, state, hits, cover_cache, cover_surface, on_surface, hdr.rev);
}

fn ui_make_action(
    tree:   const kometa_ipc::UiTree&,
    idx:    i64,
    eff_id: const u8[:],
) -> UiActionPayload {
    var act_id: u8[..64] = [];
    ui_node_effective_action(tree, idx, act_id);
    var out = UiActionPayload { triggered: true, .. };
    kometa_ipc::ipc_set_text8(out.node_id[..], out.node_id_len, eff_id);
    kometa_ipc::ipc_set_text8(out.action_id[..], out.action_id_len, act_id[..]);
    return out;
}

fn ui_find_node_by_id(tree: const kometa_ipc::UiTree&, target_id: const u8[:]) -> i64 {
    guard target_id.len > 0 else { return -1; }
    let ncnt = clamp(tree.node_count, 0, kometa_ipc::UI_MAX_NODES);
    var eff_id: u8[..64] = [];
    for idx in ncnt {
        ui_node_effective_id(tree, idx, eff_id);
        if eff_id[..] == target_id { return idx; }
    }
    return -1;
}

fn ui_cycle_focus(tree: const kometa_ipc::UiTree&, state: UiNodeState&, reverse: bool) -> bool {
    let ncnt = clamp(tree.node_count, 0, kometa_ipc::UI_MAX_NODES);
    var f_nodes: i64[128] = [0; 128];
    var f_cnt:   i64      = 0;
    for idx in ncnt {
        if ui_node_is_focusable(tree.nodes[idx]) {
            f_nodes[f_cnt] = idx;
            f_cnt += 1;
        }
    }
    guard f_cnt > 0 else { return false; }

    let cur = state.focused_id();
    var cur_pos: i64      = -1;
    var eff_id:  u8[..64] = [];
    for k in f_cnt {
        ui_node_effective_id(tree, f_nodes[k], eff_id);
        if eff_id[..] == cur {
            cur_pos = k;
            break;
        }
    }
    let next_pos = if cur_pos < 0 {
        if reverse { f_cnt - 1 } else { 0 }
    } else if reverse {
        (cur_pos + f_cnt - 1) % f_cnt
    } else {
        (cur_pos + 1) % f_cnt
    };
    ui_node_effective_id(tree, f_nodes[next_pos], eff_id);
    state.set_focus(eff_id[..]);
    return true;
}

fn ui_activate_toggle(
    tree:   const kometa_ipc::UiTree&,
    idx:    i64,
    eff_id: const u8[:],
    state:  UiNodeState&,
) -> UiActionPayload {
    let si = state.ensure_slot(eff_id, kometa_ipc::UiNodeKind.Toggle);
    let next_chk = if si >= 0 { !state.slots[si].checked } else { !tree.nodes[idx].checked };
    if si >= 0 {
        state.slots[si].checked = next_chk;
        state.slots[si].dirty = true;
    }
    var act = ui_make_action(tree, idx, eff_id);
    act.checked = next_chk;
    kometa_ipc::ipc_set_text16(act.value[..], act.value_len, if next_chk { "true" } else { "false" });
    return act;
}

fn ui_step_select(
    tree:   const kometa_ipc::UiTree&,
    idx:    i64,
    eff_id: const u8[:],
    delta:  i64,
    state:  UiNodeState&,
) -> UiActionPayload {
    let oc = clamp(tree.nodes[idx].option_count as i64, 0, kometa_ipc::UI_NODE_MAX_OPTIONS);
    let si = state.ensure_slot(eff_id, kometa_ipc::UiNodeKind.Select);
    var next_sel: i64 = 0;
    if oc > 0 {
        let cur_sel = if si >= 0 { state.slots[si].selected_idx } else { max(0, tree.nodes[idx].selected) };
        next_sel = ((cur_sel + delta) % oc + oc) % oc;
    }
    if si >= 0 {
        state.slots[si].selected_idx = next_sel;
        state.slots[si].dirty = true;
    }
    var act = ui_make_action(tree, idx, eff_id);
    act.selected_idx = next_sel;
    let opt_txt = tree.node_option(idx, next_sel);
    kometa_ipc::ipc_set_text16(act.value[..], act.value_len, opt_txt);
    return act;
}

fn ui_set_slider_value(
    tree:    const kometa_ipc::UiTree&,
    idx:     i64,
    eff_id:  const u8[:],
    raw_val: f64,
    state:   UiNodeState&,
) -> UiActionPayload {
    let n .= tree.nodes[idx];
    let lo, hi, step = ui_node_slider_bounds(n);
    var v = clamp(raw_val, lo, hi);
    if n.has_step && n.step_val > 0.0 && hi > lo {
        let steps = ((v - lo) / step + 0.5) as i64;
        v = clamp(lo + steps * step, lo, hi);
    }
    let si = state.ensure_slot(eff_id, kometa_ipc::UiNodeKind.Slider);
    if si >= 0 {
        state.slots[si].num_val = v;
        state.slots[si].dirty = true;
    }
    var act = ui_make_action(tree, idx, eff_id);
    act.num_value = v;
    var num_s: u8[..32] = [];
    format_flt(num_s, v, 1);
    kometa_ipc::ipc_set_text16(act.value[..], act.value_len, num_s[..]);
    return act;
}

fn ui_menu_item_text(tree: const kometa_ipc::UiTree&, idx: i64, item_idx: i64) -> const u8[:] {
    var items: const u8[:][16] = [""; 16];
    let cnt = ui_collect_menu_items(tree, idx, items);
    guard item_idx >= 0 && item_idx < cnt else { return ""; }
    return items[item_idx];
}

// Processes mouse and keyboard `event` against `tree` and `hits`, mutating `state`
// (focus, text/secret caret, toggle, select, slider, menu) and emitting `UiActionPayload`.
fn ui_tree_handle_event(
    tree:          const kometa_ipc::UiTree&,
    state:         UiNodeState&,
    hits:          const UiHitRegistry&,
    event:         loon_terminal::Event,
    paste_payload: const u8[:] = "",
) -> UiActionPayload, bool {
    guard tree.node_count > 0 else { return UiActionPayload { .. }, false; }
    if !state.has_synced {
        state.sync_tree(tree, state.synced_revision);
    }

    match event {
        Mouse mv => {
            let m = mv.mouse;
            let hit_i = hits.hit_test(m.x, m.y);
            if m.action == loon_terminal::MouseAction.Scroll {
                guard hit_i >= 0 else { return UiActionPayload { .. }, false; }
                let box .= hits.boxes[hit_i];
                guard box.role == UiHitRole.MenuRow else { return UiActionPayload { .. }, false; }
                let n_idx = box.tag as i64;
                guard n_idx >= 0 && n_idx < tree.node_count else { return UiActionPayload { .. }, false; }
                var eff_id: u8[..64] = [];
                ui_node_effective_id(tree, n_idx, eff_id);
                let si = state.ensure_slot(eff_id[..], kometa_ipc::UiNodeKind.Menu);
                var items: const u8[:][16] = [""; 16];
                let cnt = ui_collect_menu_items(tree, n_idx, items);
                if si >= 0 && cnt > 0 {
                    let delta: i64 = if m.button == loon_terminal::MouseButton.WheelUp { -1 } else { 1 };
                    state.slots[si].selected_idx = clamp(state.slots[si].selected_idx + delta, 0, cnt - 1);
                }
                return UiActionPayload { .. }, true;
            }
            guard m.action == loon_terminal::MouseAction.Press && m.button == loon_terminal::MouseButton.Left else {
                return UiActionPayload { .. }, false;
            }
            guard hit_i >= 0 else { return UiActionPayload { .. }, false; }
            let box .= hits.boxes[hit_i];
            if !box.enabled {
                return UiActionPayload { .. }, true;
            }
            let n_idx = box.tag as i64;
            guard n_idx >= 0 && n_idx < tree.node_count else { return UiActionPayload { .. }, false; }

            var eff_id: u8[..64] = [];
            ui_node_effective_id(tree, n_idx, eff_id);
            if box.role != UiHitRole.CloseWindow {
                state.set_focus(eff_id[..]);
            }

            match box.role {
                CloseWindow => {
                    return ui_make_action(tree, n_idx, eff_id[..]), true;
                },
                Button, Pill => {
                    var act = ui_make_action(tree, n_idx, eff_id[..]);
                    let val = tree.node_value(n_idx);
                    let lbl = tree.node_label(n_idx);
                    kometa_ipc::ipc_set_text16(act.value[..], act.value_len, if val.len > 0 { val } else { lbl });
                    return act, true;
                },
                Toggle => {
                    return ui_activate_toggle(tree, n_idx, eff_id[..], state), true;
                },
                Select => {
                    return ui_step_select(tree, n_idx, eff_id[..], 1, state), true;
                },
                Input => {
                    let si = state.ensure_slot(eff_id[..], kometa_ipc::UiNodeKind.Input);
                    if si >= 0 {
                        let txt_len = state.slots[si].text_len as i64;
                        let col = max(0, (m.x - box.rect.x) as i64);
                        state.slots[si].caret = ui_utf8_byte_at_col(state.slots[si].text[..txt_len], col);
                    }
                    return UiActionPayload { .. }, true;
                },
                Slider => {
                    let lo, hi, _ = ui_node_slider_bounds(tree.nodes[n_idx]);
                    let t = if box.rect.width > 1 {
                        clamp(((m.x - box.rect.x) as f64) / (box.rect.width - 1), 0.0, 1.0)
                    } else {
                        0.0
                    };
                    return ui_set_slider_value(tree, n_idx, eff_id[..], lo + t * (hi - lo), state), true;
                },
                MenuRow => {
                    let si = state.ensure_slot(eff_id[..], kometa_ipc::UiNodeKind.Menu);
                    let row_i = box.index as i64;
                    if si >= 0 {
                        state.slots[si].selected_idx = row_i;
                        state.slots[si].dirty = true;
                    }
                    var act = ui_make_action(tree, n_idx, eff_id[..]);
                    act.selected_idx = row_i;
                    kometa_ipc::ipc_set_text16(act.value[..], act.value_len, ui_menu_item_text(tree, n_idx, row_i));
                    return act, true;
                },
                _ => { return UiActionPayload { .. }, false; },
            }
        },
        Paste => {
            let f_idx = ui_find_node_by_id(tree, state.focused_id());
            guard f_idx >= 0 && tree.nodes[f_idx].kind == kometa_ipc::UiNodeKind.Input && !tree.nodes[f_idx].disabled else {
                return UiActionPayload { .. }, false;
            }
            var eff_id: u8[..64] = [];
            ui_node_effective_id(tree, f_idx, eff_id);
            let si = state.ensure_slot(eff_id[..], kometa_ipc::UiNodeKind.Input);
            guard si >= 0 else { return UiActionPayload { .. }, false; }
            let changed = ui_buf_edit_handle(state.slots[si].text, state.slots[si].text_len, state.slots[si].caret, event, paste_payload);
            if changed { state.slots[si].dirty = true; }
            return UiActionPayload { .. }, changed;
        },
        Key kv => {
            let key = kv.key;
            if key.action == loon_terminal::KeyAction.Release {
                return UiActionPayload { .. }, false;
            }
            if key.code == loon_terminal::KeyCode.Tab {
                let moved = ui_cycle_focus(tree, state, key.modifiers.shift);
                return UiActionPayload { .. }, moved;
            }
            var f_idx = ui_find_node_by_id(tree, state.focused_id());
            if f_idx < 0 {
                let _ = ui_cycle_focus(tree, state, false);
                f_idx = ui_find_node_by_id(tree, state.focused_id());
            }
            guard f_idx >= 0 && !tree.nodes[f_idx].disabled else {
                return UiActionPayload { .. }, false;
            }
            var eff_id: u8[..64] = [];
            ui_node_effective_id(tree, f_idx, eff_id);
            let n .= tree.nodes[f_idx];

            match n.kind {
                Input => {
                    let si = state.ensure_slot(eff_id[..], kometa_ipc::UiNodeKind.Input);
                    guard si >= 0 else { return UiActionPayload { .. }, false; }
                    if key.code == loon_terminal::KeyCode.Enter {
                        var act = ui_make_action(tree, f_idx, eff_id[..]);
                        let cur_txt = kometa_ipc::ipc_text(state.slots[si].text[..], state.slots[si].text_len);
                        kometa_ipc::ipc_set_text16(act.value[..], act.value_len, cur_txt);
                        return act, true;
                    }
                    let edited = ui_buf_edit_handle(state.slots[si].text, state.slots[si].text_len, state.slots[si].caret, event, "");
                    if edited { state.slots[si].dirty = true; }
                    return UiActionPayload { .. }, edited;
                },
                Button => {
                    if key.code == loon_terminal::KeyCode.Enter || (key.code == loon_terminal::KeyCode.Character && key.scalar == ' ') {
                        var act = ui_make_action(tree, f_idx, eff_id[..]);
                        let val = tree.node_value(f_idx);
                        let lbl = tree.node_label(f_idx);
                        kometa_ipc::ipc_set_text16(act.value[..], act.value_len, if val.len > 0 { val } else { lbl });
                        return act, true;
                    }
                    return UiActionPayload { .. }, false;
                },
                Toggle => {
                    if key.code == loon_terminal::KeyCode.Enter || (key.code == loon_terminal::KeyCode.Character && key.scalar == ' ') {
                        return ui_activate_toggle(tree, f_idx, eff_id[..], state), true;
                    }
                    return UiActionPayload { .. }, false;
                },
                Select => {
                    if key.code == loon_terminal::KeyCode.Left {
                        return ui_step_select(tree, f_idx, eff_id[..], -1, state), true;
                    }
                    if key.code == loon_terminal::KeyCode.Right || key.code == loon_terminal::KeyCode.Enter || (key.code == loon_terminal::KeyCode.Character && key.scalar == ' ') {
                        return ui_step_select(tree, f_idx, eff_id[..], 1, state), true;
                    }
                    return UiActionPayload { .. }, false;
                },
                Slider => {
                    let lo, hi, step = ui_node_slider_bounds(n);
                    let si = state.ensure_slot(eff_id[..], kometa_ipc::UiNodeKind.Slider);
                    let cur_v = if si >= 0 { state.slots[si].num_val } else { ui_node_slider_initial(tree, f_idx, lo, hi) };
                    if key.code == loon_terminal::KeyCode.Left {
                        return ui_set_slider_value(tree, f_idx, eff_id[..], cur_v - step, state), true;
                    }
                    if key.code == loon_terminal::KeyCode.Right {
                        return ui_set_slider_value(tree, f_idx, eff_id[..], cur_v + step, state), true;
                    }
                    return UiActionPayload { .. }, false;
                },
                Menu => {
                    let si = state.ensure_slot(eff_id[..], kometa_ipc::UiNodeKind.Menu);
                    var items: const u8[:][16] = [""; 16];
                    let cnt = ui_collect_menu_items(tree, f_idx, items);
                    guard si >= 0 && cnt > 0 else { return UiActionPayload { .. }, false; }
                    if key.code == loon_terminal::KeyCode.Up || (key.code == loon_terminal::KeyCode.Character && key.scalar == 'k') {
                        state.slots[si].selected_idx = (state.slots[si].selected_idx + cnt - 1) % cnt;
                        return UiActionPayload { .. }, true;
                    }
                    if key.code == loon_terminal::KeyCode.Down || (key.code == loon_terminal::KeyCode.Character && key.scalar == 'j') {
                        state.slots[si].selected_idx = (state.slots[si].selected_idx + 1) % cnt;
                        return UiActionPayload { .. }, true;
                    }
                    if key.code == loon_terminal::KeyCode.Home {
                        state.slots[si].selected_idx = 0;
                        return UiActionPayload { .. }, true;
                    }
                    if key.code == loon_terminal::KeyCode.End {
                        state.slots[si].selected_idx = cnt - 1;
                        return UiActionPayload { .. }, true;
                    }
                    if key.code == loon_terminal::KeyCode.Enter || (key.code == loon_terminal::KeyCode.Character && key.scalar == ' ') {
                        let sel_i = clamp(state.slots[si].selected_idx, 0, cnt - 1);
                        var act = ui_make_action(tree, f_idx, eff_id[..]);
                        act.selected_idx = sel_i;
                        kometa_ipc::ipc_set_text16(act.value[..], act.value_len, items[sel_i]);
                        return act, true;
                    }
                    return UiActionPayload { .. }, false;
                },
                _ => { return UiActionPayload { .. }, false; },
            }
        },
        _ => { return UiActionPayload { .. }, false; },
    }
}
