namespace loon;

import std;
import src.core.frame;
import src.core.layout;
import src.core.style;
import src.terminal.events;

struct Binding {
    keys:        const loon_terminal::Key[:],
    label:       const u8[:],
    description: const u8[:] = "",
    enabled:     bool        = true,
}

fn key_matches(binding: Binding, key: loon_terminal::Key) -> bool {
    if !binding.enabled || key.action == loon_terminal::KeyAction.Release { return false; }
    for candidate in binding.keys {
        if candidate.code == key.code && candidate.scalar == key.scalar && candidate.number == key.number
            && candidate.modifiers == key.modifiers { return true; }
    }
    return false;
}

fn key_help(frame: Frame&, requested: Rect, bindings: const Binding[:], expanded: bool = false, style: Style = Style { .. }) {
    let area = intersect(frame.area, requested);
    if area.width <= 0 || area.height <= 0 { return; }
    var line: u8[>..] = [];
    var row = area.y;
    for binding in bindings {
        if !binding.enabled || binding.label == "" { continue; }
        if line.len > 0 { line.append("  ·  "); }
        line.append(binding.label);
        if binding.description != "" { line.append(" "); line.append(binding.description); }
        if expanded {
            text(frame, area, area.x, row, line, style);
            line.clear();
            row += 1;
            if row >= detail_bottom(area) { return; }
        }
    }
    if line.len != 0 { text(frame, area, area.x, row, line, style); }
}

struct Paginator { page: i64 = 0, page_size: i64 = 10 }

fn page_count(count: i64, size: i64) -> i64 {
    return if count <= 0 || size <= 0 { 0 } else { 1 + (count - 1) / size };
}

fn page_move(state: Paginator&, count: i64, delta: i64) {
    let last = max(0, page_count(count, state.page_size) - 1);
    let from = clamp(state.page, 0, last);
    state.page = from + clamp(delta, -from, last - from);
}

fn page_bounds(state: Paginator, count: i64) -> i64, i64 {
    let pages = page_count(count, state.page_size);
    if pages == 0 { return 0, 0; }
    let start = clamp(state.page, 0, pages - 1) * state.page_size;
    return start, start + min(state.page_size, count - start);
}

fn paginator(frame: Frame&, area: Rect, state: Paginator, count: i64, dots: bool = false, style: Style = Style { .. }) {
    let pages = page_count(count, state.page_size);
    if pages == 0 { return; }
    let current = clamp(state.page, 0, pages - 1);
    if dots && pages <= max(0, area.width) {
        let visible = intersect(frame.area, area);
        for i in visible.width {
            let x = visible.x + i;
            let page = (x as i64) - area.x;
            if page >= pages { break; }
            text(frame, area, x, area.y, if page == current { "●" } else { "○" }, style);
        }
    } else { text(frame, area, area.x, area.y, str(current + 1, "/", pages), style); }
}

const SPINNER_DOTS: (const u8[:])[10] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];

fn spinner(frame: Frame&, area: Rect, elapsed_ms: i64, period_ms: i64 = 80,
           frames: const u8[:][:] = SPINNER_DOTS[..], style: Style = Style { .. }) {
    if frames.len == 0 || period_ms <= 0 { return; }
    text(frame, area, area.x, area.y, frames[(max(0, elapsed_ms) / period_ms) % frames.len], style);
}

struct Stopwatch { started_ms: i64 = -1, stored_ms: i64 = 0 }

fn stopwatch_elapsed(state: Stopwatch, now_ms: i64) -> i64 {
    if state.started_ms < 0 { return state.stored_ms; }
    let elapsed = max(state.started_ms, now_ms) - state.started_ms;
    return state.stored_ms + min(elapsed, 9223372036854775807 - state.stored_ms);
}

fn stopwatch_start(state: Stopwatch&, now_ms: i64) {
    if state.started_ms < 0 { state.started_ms = max(now_ms, 0); }
}

fn stopwatch_stop(state: Stopwatch&, now_ms: i64) {
    state.stored_ms = stopwatch_elapsed(state, now_ms);
    state.started_ms = -1;
}

fn countdown(state: Stopwatch, duration_ms: i64, now_ms: i64) -> i64 {
    return max(0, max(0, duration_ms) - stopwatch_elapsed(state, now_ms));
}

fn clock_display(frame: Frame&, area: Rect, milliseconds: i64, style: Style = Style { .. }) {
    let seconds = (max(0, milliseconds) / 1000) as u64;
    var label: u8[>..] = [];
    if seconds >= 3600 { format_uint(label, seconds / 3600, 10, 0, '0'); label.push(':'); }
    format_uint(label, (seconds / 60) % 60, 10, 2, '0');
    label.push(':');
    format_uint(label, seconds % 60, 10, 2, '0');
    text(frame, area, area.x, area.y, label, style);
}

fn virtual_cursor(frame: Frame&, position: Point, elapsed_ms: i64 = 0, blink_ms: i64 = 0,
                  style: StylePatch = StylePatch { reverse: Toggle.On, .. }) {
    if blink_ms > 0 && (max(elapsed_ms, 0) / blink_ms) % 2 == 1 { return; }
    style_area(frame, Rect { position.x, position.y, 1, 1 }, style);
}
