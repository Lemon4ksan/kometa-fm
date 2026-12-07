namespace loon;

import std;
import src.core.frame;
import src.core.layout;
import src.core.style;
import src.core.text;
import src.terminal.events;

root struct Editor {
    value: u8[>..] = [],
    caret: i64     = 0,
}

struct EditorOptions {
    multiline:         bool        = false,
    max_bytes:         i64         = 1048576,
    placeholder:       const u8[:] = "",
    masked:            bool        = false,
    focused:           bool        = true,
    style:             Style       = Style { .. },
    placeholder_style: Style       = Style { dim: true, .. },
}

fn detail_editor_position(value: const u8[:], at: i64) -> i64 {
    let target = clamp(at, 0, value.len);
    var position = 0;
    while position < target { position = detail_grapheme(value, position).end; }
    return position;
}

fn editor_insert(editor: Editor&, value: const u8[:], options: EditorOptions = EditorOptions { .. }) -> bool {
    let limit = max(0, options.max_bytes - editor.value.len);
    if limit == 0 { return false; }
    var clean: u8[>..] = [];
    var at = 0;
    while at < value.len {
        let grain = detail_grapheme(value, at);
        let rune = detail_decode(value, at);
        let code = rune.value;
        if code == 13 || code == 10 {
            if options.multiline {
                if clean.len == limit { break; }
                clean.push('\n');
            }
        } else if code >= 32 && !(code >= 127 && code <= 159) {
            let bytes = if !rune.valid { "�" } else { value[at..grain.end] };
            if bytes.len > limit - clean.len { break; }
            clean.append(bytes);
        }
        at = grain.end;
    }
    if clean.len == 0 { return false; }
    let start = detail_editor_position(editor.value, editor.caret);
    var tail: u8[>..] = [];
    tail.append(editor.value[start..]);
    editor.value.resize(start);
    editor.value.append(clean);
    editor.value.append(tail);
    editor.caret = detail_editor_position(editor.value, start + clean.len);
    return true;
}

fn editor_set(editor: Editor&, value: const u8[:], options: EditorOptions = EditorOptions { .. }) {
    editor.value.clear();
    editor.caret = 0;
    editor_insert(editor, value, options);
}

fn detail_editor_previous(value: const u8[:], at: i64) -> i64 {
    var position = 0;
    var previous = 0;
    while position < at {
        previous = position;
        position = detail_grapheme(value, position).end;
    }
    return previous;
}

fn detail_editor_line_start(value: const u8[:], at: i64) -> i64 {
    var start = at;
    while start > 0 && value[start - 1] != '\n' { start -= 1; }
    return start;
}

fn detail_editor_line_end(value: const u8[:], at: i64) -> i64 {
    var end = at;
    while end < value.len && value[end] != '\n' { end += 1; }
    return end;
}

fn detail_editor_vertical(value: const u8[:], at: i64, down: bool) -> i64 {
    let start = detail_editor_line_start(value, at);
    let end = detail_editor_line_end(value, at);
    if (down && end == value.len) || (!down && start == 0) { return at; }
    let target = text_width(value[start..at]);
    var position = if down { end + 1 } else { detail_editor_line_start(value, start - 1) };
    let limit = detail_editor_line_end(value, position);
    var column = 0;
    while position < limit {
        let grain = detail_grapheme(value, position);
        if column + grain.width > target { break; }
        column += grain.width;
        position = grain.end;
    }
    return position;
}

fn detail_editor_erase(editor: Editor&, start: i64, end: i64) {
    if start == end { return; }
    for i in end..editor.value.len { editor.value[start + i - end] = editor.value[i]; }
    editor.value.resize(editor.value.len - (end - start));
    editor.caret = detail_editor_position(editor.value, start);
}

fn editor_handle(editor: Editor&, event: loon_terminal::Event, payload: const u8[:] = "",
                 options: EditorOptions = EditorOptions { .. }) -> bool {
    if !options.focused { return false; }
    if event == loon_terminal::Event.Paste { return editor_insert(editor, payload, options); }
    let key = match event { Key value => value.key, _ => { return false; } };
    if key.action == loon_terminal::KeyAction.Release { return false; }
    let caret = detail_editor_position(editor.value, editor.caret);
    let previous = detail_editor_previous(editor.value, caret);
    let next = if caret == editor.value.len { caret } else { detail_grapheme(editor.value, caret).end };
    match key.code {
        Left => { editor.caret = previous; },
        Right => { editor.caret = next; },
        Home => { editor.caret = if key.modifiers.control { 0 } else { detail_editor_line_start(editor.value, caret) }; },
        End => { editor.caret = if key.modifiers.control { editor.value.len } else { detail_editor_line_end(editor.value, caret) }; },
        Up, Down => {
            if !options.multiline { return false; }
            editor.caret = detail_editor_vertical(editor.value, caret, key.code == loon_terminal::KeyCode.Down);
        },
        Backspace => { detail_editor_erase(editor, previous, caret); },
        Delete => { detail_editor_erase(editor, caret, next); },
        Enter => { return options.multiline && editor_insert(editor, "\n", options); },
        Character => {
            if key.modifiers.control || key.modifiers.alt || key.modifiers.super_key || key.scalar < 32
                || key.scalar > 0x10ffff || (key.scalar >= 0xd800 && key.scalar <= 0xdfff) { return false; }
            var bytes: u8[>..] = [];
            push_utf8(bytes, key.scalar);
            return editor_insert(editor, bytes, options);
        },
        _ => { return false; },
    }
    return true;
}

struct EditorGlyph { start: i64, end: i64, x: i64, y: i64, width: i32 }

fn editor_draw(frame: Frame&, requested: Rect, editor: const Editor&, options: EditorOptions = EditorOptions { .. }) {
    let area = intersect(frame.area, requested);
    if area.width <= 0 || area.height <= 0 { return; }
    fill(frame, area, options.style);
    if editor.value.len == 0 {
        text(frame, area, area.x, area.y, options.placeholder, options.placeholder_style);
        if options.focused { set_cursor(frame, area.x, area.y); }
        return;
    }

    let caret = detail_editor_position(editor.value, editor.caret);
    var glyphs: EditorGlyph[>..] = [];
    var x = 0;
    var y = 0;
    var at = 0;
    var caret_x = 0;
    var caret_y = 0;
    while at < editor.value.len {
        if editor.value[at] == '\n' {
            if at == caret { caret_x = x; caret_y = y; }
            x = 0;
            y += 1;
            at += 1;
            continue;
        }
        let grain = detail_grapheme(editor.value, at);
        let width: i32 = if options.masked { 1 } else { grain.width };
        if options.multiline && x > 0 && x + width > area.width { x = 0; y += 1; }
        if at == caret { caret_x = x; caret_y = y; }
        glyphs.push(EditorGlyph { at, grain.end, x, y, width });
        x += width;
        at = grain.end;
    }
    if caret == editor.value.len { caret_x = x; caret_y = y; }
    if options.multiline && caret_x >= area.width { caret_x = 0; caret_y += 1; }
    let offset_x = if options.multiline { 0 } else { max(0, caret_x - area.width + 1) };
    let offset_y = if options.multiline { max(0, caret_y - area.height + 1) } else { caret_y };
    for glyph in glyphs {
        let dest_x = glyph.x - offset_x;
        let dest_y = glyph.y - offset_y;
        if dest_x < 0 || dest_x + glyph.width > area.width || dest_y < 0 || dest_y >= area.height { continue; }
        let bytes = if options.masked { "•" } else { editor.value[glyph.start..glyph.end] };
        text(frame, area, area.x + dest_x as i32, area.y + dest_y as i32, bytes, options.style);
    }
    if options.focused { set_cursor(frame, area.x + (caret_x - offset_x) as i32, area.y + (caret_y - offset_y) as i32); }
}
