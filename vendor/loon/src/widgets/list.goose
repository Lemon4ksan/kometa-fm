namespace loon;

import std;
import src.core.frame;
import src.core.layout;
import src.core.style;
import src.core.paragraph;

struct ListState {
    selected: i64 = -1,
    offset:   i64 = 0,
}

fn list_move(state: ListState&, count: i64, delta: i64) {
    if count <= 0 {
        state.selected = -1;
        state.offset = 0;
    } else if delta != 0 {
        let from = clamp(state.selected, -1, count - 1);
        if from < 0 {
            state.selected = if delta > 0 { min(delta - 1, count - 1) } else { 0 };
        } else {
            state.selected = from + clamp(delta, -from, count - 1 - from);
        }
    }
}

fn list(frame: Frame&, area: Rect, items: const u8[:][:], state: ListState&,
        normal: Style = Style { .. }, selected: Style = Style { reverse: true, .. }) {
    let rows = max(area.height, 0) as i64;
    if items.len == 0 {
        state.selected = -1;
    } else {
        state.selected = clamp(state.selected, -1, items.len - 1);
    }
    state.offset = clamp(state.offset, 0, max(0, items.len - rows));
    if rows > 0 && state.selected >= 0 {
        if state.selected < state.offset { state.offset = state.selected; }
        if state.selected - state.offset >= rows { state.offset = state.selected - rows + 1; }
    }
    fill(frame, area, normal);
    let clipped = intersect(frame.area, area);
    if clipped.width == 0 { return; }
    for row in clipped.height {
        let y = clipped.y + row;
        let index = state.offset + ((y as i64) - area.y);
        if index >= items.len { break; }
        let style = if index == state.selected { selected } else { normal };
        let line = Rect { area.x, y, area.width, 1 };
        if index == state.selected { fill(frame, line, style); }
        text(frame, line, area.x, y, items[index], style);
    }
}

enum ListDirection { Down, Up }

struct ListItem {
    text:  const u8[:]   = "",
    lines: const Line[:] = EMPTY_LINES[..],
    style: StylePatch    = StylePatch { .. },
}

struct ListOptions {
    style:          Style         = Style { .. },
    highlight:      StylePatch    = StylePatch { reverse: Toggle.On, .. },
    marker:         const u8[:]   = "",
    reserve_marker: bool          = true,
    repeat_marker:  bool          = false,
    direction:      ListDirection = ListDirection.Down,
    scroll_padding: i32           = 0,
}

fn detail_item_height(item: ListItem) -> i64 {
    if item.lines.len > 0 { return item.lines.len; }
    var rows = 1;
    for ch in item.text { if ch == '\n' { rows += 1; } }
    return rows;
}

fn list(frame: Frame&, area: Rect, items: const ListItem[:], state: ListState&,
        options: ListOptions = ListOptions { .. }) {
    let viewport = max(area.height, 0) as i64;
    state.selected = clamp(state.selected, -1, items.len - 1);
    state.offset = clamp(state.offset, 0, max(0, items.len - 1));
    fill(frame, area, options.style);
    if viewport == 0 || area.width <= 0 || items.len == 0 { return; }
    if state.selected >= 0 {
        let padding = min(max(options.scroll_padding, 0) as i64, (viewport - 1) / 2);
        let first = max(0, state.selected - padding);
        let last = state.selected + min(padding, items.len - 1 - state.selected);
        state.offset = min(state.offset, first);
        var used = 0;
        for index in state.offset..last + 1 { used += detail_item_height(items[index]); }
        while state.offset < state.selected && used > viewport {
            used -= detail_item_height(items[state.offset]);
            state.offset += 1;
        }
    }
    let marker_width = min(text_width(options.marker), max(0, area.width));
    var rows = 0;
    for index in state.offset..items.len {
        if rows >= viewport { break; }
        let item = items[index];
        let height = min(detail_item_height(item), viewport - rows);
        let offset = if options.direction == ListDirection.Down { rows } else { viewport - rows - height };
        let y = min(MAX_COORDINATE, area.y + offset) as i32;
        let selected = state.selected == index;
        var style = patch_style(options.style, item.style);
        if selected { style = patch_style(style, options.highlight); }
        let row_area = Rect { area.x, y, area.width, height as i32 };
        fill(frame, row_area, style);
        let prefix = if selected || options.reserve_marker { marker_width as i32 } else { 0 };
        let content = inner(row_area, Insets { left: prefix, .. });
        let layout = Paragraph { style: style, .. };
        if item.lines.len > 0 { paragraph(frame, content, item.lines, layout); }
        else { paragraph(frame, content, item.text, layout); }
        if selected && prefix > 0 {
            let marker = Rect { area.x, y, prefix, if options.repeat_marker { height as i32 } else { 1 } };
            let clip = intersect(frame.area, marker);
            for i in clip.height { text(frame, marker, marker.x, clip.y + i, options.marker, style); }
        }
        rows += height;
    }
}
