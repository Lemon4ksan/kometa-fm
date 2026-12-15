// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Smooth, UTF-8-aware marquee scrolling and ellipsis truncation helpers for kometa-tui.
// Uses grapheme display widths so multi-byte Cyrillic and emoji sequences are never split.
namespace kometa_tui;

import std;
import loon from "nicodes/loon@v0.7.1";

// ~30 ms per tick (~33 FPS) comfortable ping-pong marquee cadence.
const MARQUEE_START_HOLD_TICKS:  u64 = 66;
const MARQUEE_FWD_TICKS_PER_COL: u64 = 6;
const MARQUEE_END_HOLD_TICKS:    u64 = 54;
const MARQUEE_REV_TICKS_PER_COL: u64 = 5;

// Returns `(next_byte, col_width)` for the single UTF-8 grapheme starting at `at`.
// Guarantees `next_byte > at` whenever `0 <= at < src.len`.
//
// Example:
//   tui_utf8_next_grapheme("Привет", 0) -> (2, 1)
//   tui_utf8_next_grapheme("🎵a", 0)     -> (4, 2)
fn tui_utf8_next_grapheme(src: const u8[:], at: i64) -> i64, i64 {
    guard at >= 0 && at < src.len else {
        return clamp(at, 0, src.len), 0;
    }
    let g = loon::detail_grapheme(src, at);
    let end_idx = if g.end > at { min(g.end, src.len) } else { at + 1 };
    let w = max(1, g.width as i64);
    return end_idx, w;
}

// Returns total terminal column width of `src` by summing grapheme widths.
fn tui_utf8_display_width(src: const u8[:]) -> i64 {
    return loon::text_width(src);
}

// Counts grapheme display units in `src` without splitting multi-byte UTF-8 sequences.
fn tui_utf8_count_runes(src: const u8[:]) -> i64 {
    let n = src.len;
    var count: i64 = 0;
    var at:    i64 = 0;
    while at < n {
        let next_at, _ = tui_utf8_next_grapheme(src, at);
        at = next_at;
        count += 1;
    }
    return count;
}

// Returns the byte offset of the `step_idx`-th grapheme in `src` (clamped to `[0, src.len]`).
fn tui_utf8_byte_at_step(src: const u8[:], step_idx: i64) -> i64 {
    guard step_idx > 0 else { return 0; }
    let n = src.len;
    var step: i64 = 0;
    var at:   i64 = 0;
    while at < n && step < step_idx {
        let next_at, _ = tui_utf8_next_grapheme(src, at);
        at = next_at;
        step += 1;
    }
    return at;
}

// Finds `(end_byte, used_cols)` for the longest prefix starting at `start_byte` fitting in `max_cols`.
//
// Example:
//   tui_utf8_fit_prefix("AB🎵CD", 0, 3) -> (2, 2)  // "AB" (adding '🎵' would exceed 3 cols)
fn tui_utf8_fit_prefix(src: const u8[:], start_byte: i64, max_cols: i64) -> i64, i64 {
    let n = src.len;
    guard max_cols > 0 && start_byte >= 0 && start_byte < n else {
        return clamp(start_byte, 0, n), 0;
    }
    var at = start_byte;
    var cols: i64 = 0;
    while at < n {
        let next_at, w = tui_utf8_next_grapheme(src, at);
        if cols + w > max_cols { break; }
        cols += w;
        at = next_at;
    }
    return at, cols;
}

// Computes the smallest grapheme step `k` whose remaining suffix fits within `max_cols` columns.
fn tui_utf8_max_scroll_steps(src: const u8[:], max_cols: i64) -> i64 {
    let n = src.len;
    guard max_cols > 0 && n > 0 else { return 0; }
    let total_cols = tui_utf8_display_width(src);
    if total_cols <= max_cols { return 0; }

    var at:          i64 = 0;
    var step:        i64 = 0;
    var prefix_cols: i64 = 0;
    while at < n {
        let next_at, w = tui_utf8_next_grapheme(src, at);
        prefix_cols += w;
        step += 1;
        at = next_at;
        if total_cols - prefix_cols <= max_cols {
            if at >= n && step > 0 { return step - 1; }
            return step;
        }
    }
    return max(0, step - 1);
}

// Truncates `src` into `out` so display width never exceeds `max_cols`, appending `"..."` on overflow.
// Gracefully emits up to `max_cols` dots when `max_cols <= 3`, and never cuts UTF-8 sequences.
//
// Example:
//   tui_utf8_truncate_dots("Привет мир", 6, out) -> "При..."
//   tui_utf8_truncate_dots("Привет мир", 2, out) -> ".."
fn tui_utf8_truncate_dots<B>(src: const u8[:], max_cols: i64, out: B&) {
    out.clear();
    guard max_cols > 0 && src.len > 0 else { return; }

    let total_cols = tui_utf8_display_width(src);
    if total_cols <= max_cols {
        out.append(src);
        return;
    }
    if max_cols <= 3 {
        let dots: const u8[:] = "...";
        if max_cols <= dots.len {
            out.append(dots[..max_cols]);
        }
        return;
    }
    let prefix_end, _ = tui_utf8_fit_prefix(src, 0, max_cols - 3);
    if prefix_end > 0 && prefix_end <= src.len {
        out.append(src[..prefix_end]);
    }
    out.append("...");
}

// Computes the deterministic ping-pong grapheme offset `[0..max_off]` for elapsed `tick_delta`.
fn tui_marquee_step_for_tick(max_off: i64, tick_delta: u64) -> i64 {
    guard max_off > 0 else { return 0; }
    let fwd_steps = (max_off - 1) as u64;
    let fwd_ticks = fwd_steps * MARQUEE_FWD_TICKS_PER_COL;
    let rev_ticks = fwd_steps * MARQUEE_REV_TICKS_PER_COL;
    let cycle = MARQUEE_START_HOLD_TICKS + fwd_ticks + MARQUEE_END_HOLD_TICKS + rev_ticks;
    let phase = tick_delta % cycle;

    if phase < MARQUEE_START_HOLD_TICKS { return 0; }
    let p1 = phase - MARQUEE_START_HOLD_TICKS;
    if p1 < fwd_ticks {
        return 1 + ((p1 / MARQUEE_FWD_TICKS_PER_COL) as i64);
    }
    let p2 = p1 - fwd_ticks;
    if p2 < MARQUEE_END_HOLD_TICKS { return max_off; }
    let p3 = p2 - MARQUEE_END_HOLD_TICKS;
    return (max_off - 1) - ((p3 / MARQUEE_REV_TICKS_PER_COL) as i64);
}

// Computes the pure deterministic grapheme offset for `(src, max_cols, tick_delta)`.
fn tui_marquee_offset(src: const u8[:], max_cols: i64, tick_delta: u64) -> i64 {
    let max_off = tui_utf8_max_scroll_steps(src, max_cols);
    return tui_marquee_step_for_tick(max_off, tick_delta);
}

// Renders a gentle, UTF-8-safe ping-pong marquee window of `src` within `max_cols` into `out`.
// Holds calmly at start (~2.0-2.2s), scrolls ~5.5 chars/s, pauses at end (~1.8s), then gently reverses.
// When `src` already fits within `max_cols`, copies `src` verbatim with zero scroll.
// Pass `reset_gen` as the tick baseline captured on track/selection change (`tick_delta = tick - reset_gen`).
//
// Example:
//   tui_marquee_window("Привет, компилятор!", 10, 0, 0, out)  -> "Привет, ко"
//   tui_marquee_window("Short", 10, 120, 0, out)             -> "Short"
fn tui_marquee_window<B>(src: const u8[:], max_cols: i64, tick: u64, reset_gen: u64, out: B&) {
    out.clear();
    guard max_cols > 0 && src.len > 0 else { return; }

    let max_off = tui_utf8_max_scroll_steps(src, max_cols);
    if max_off <= 0 {
        out.append(src);
        return;
    }

    let tick_delta: u64 = if tick >= reset_gen { tick - reset_gen } else { 0 };
    let step = tui_marquee_step_for_tick(max_off, tick_delta);
    let start_byte = tui_utf8_byte_at_step(src, step);
    let end_byte, _ = tui_utf8_fit_prefix(src, start_byte, max_cols);
    if start_byte >= 0 && end_byte > start_byte && end_byte <= src.len {
        out.append(src[start_byte..end_byte]);
    }
}
