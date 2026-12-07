namespace loon;

import std;
import .frame;
import .layout;
import .style;
import .text;

enum Align { Inherit, Left, Center, Right }
enum Wrap { None, Word, WordTrim, Character }

struct Span {
    text:  const u8[:],
    style: StylePatch = StylePatch { .. },
}

struct Line {
    spans: const Span[:],
    style: StylePatch = StylePatch { .. },
    align: Align      = Align.Inherit,
}

const EMPTY_LINES: Line[0] = [];

struct Paragraph {
    style:    Style = Style { .. },
    align:    Align = Align.Left,
    wrap:     Wrap  = Wrap.None,
    scroll_x: i32   = 0,
    scroll_y: i32   = 0,
}

struct TextRun {
    span:    i64,
    start:   i64,
    end:     i64,
    width:   i32,
    replace: bool,
    space:   bool,
}

fn line_width(line: Line) -> i64 {
    var width = 0;
    for span in line.spans { width += text_width(span.text); }
    return width;
}

fn detail_aligned(align: Align, room: i64, width: i64) -> i64 {
    match align {
        Right => max(0, room - width),
        Center => max(0, room - width) / 2,
        _ => 0,
    }
}

fn detail_runs(line: Line, runs: TextRun[>..]&) -> i64 {
    var width = 0;
    for index in line.spans.len {
        let value = line.spans[index].text;
        var at = 0;
        while at < value.len {
            let grain = detail_grapheme(value, at);
            let code = detail_decode(value, at).value;
            let space = code == 32 || (code >= 0x2000 && code <= 0x200A && code != 0x2007)
                        || code == 0x1680 || code == 0x205F || code == 0x3000;
            runs.push(TextRun { index, at, grain.end, grain.width, grain.replace, space });
            width += grain.width;
            at = grain.end;
        }
    }
    return width;
}

fn detail_paint_runs(frame: Frame&, clip: Rect, line: Line, runs: const TextRun[:],
                     x: i64, y: i32, base: Style) {
    var col = x;
    let end = detail_right(clip);
    let style = patch_style(base, line.style);
    for run in runs {
        if col >= end { break; }
        if col >= clip.x && col + run.width <= end {
            let span = line.spans[run.span];
            let value = if run.replace { "�" } else { span.text[run.start..run.end] };
            detail_put(frame, detail_index(frame.area, col as i32, y), value, run.width,
                       patch_style(style, span.style));
        }
        col += run.width;
    }
}

fn detail_paragraph_row(frame: Frame&, area: Rect, clip: Rect, line: Line, runs: const TextRun[:],
                        width: i64, row: i64, options: Paragraph) {
    let y = area.y + row - max(options.scroll_y, 0);
    if y < clip.y || y >= detail_bottom(clip) { return; }
    let align = if line.align == Align.Inherit { options.align } else { line.align };
    let horizontal = if options.wrap == Wrap.None { max(options.scroll_x, 0) } else { 0 };
    let x = area.x + detail_aligned(align, area.width, width) - horizontal;
    detail_paint_runs(frame, clip, line, runs, x, y as i32, options.style);
}

fn detail_wrap_line(frame: Frame&, area: Rect, clip: Rect, line: Line, options: Paragraph, row: i64&) {
    var runs: TextRun[>..] = [];
    let width = detail_runs(line, runs);
    let last = detail_bottom(clip) - area.y + max(options.scroll_y, 0);
    if options.wrap == Wrap.None || runs.len == 0 {
        detail_paragraph_row(frame, area, clip, line, runs, width, row, options);
        row += 1;
        return;
    }
    let trim = options.wrap == Wrap.WordTrim;
    let initial_row = row;
    var start = 0;
    while start < runs.len && row < last {
        if trim {
            while start < runs.len && runs[start].space { start += 1; }
            if start == runs.len { break; }
        }
        var end = start;
        var columns = 0;
        var break_after = start;
        var break_width = 0;
        while end < runs.len && columns + runs[end].width <= area.width {
            columns += runs[end].width;
            if runs[end].space && end > start { break_after = end + 1; break_width = columns; }
            end += 1;
        }
        if end == start {
            // A one-cell viewport cannot render a double-width glyph.
            start += 1;
            continue;
        }
        if end < runs.len && break_after > start && options.wrap != Wrap.Character && !runs[end].space {
            end = break_after;
            columns = break_width;
        }
        var drawn = end;
        if trim {
            while drawn > start && runs[drawn - 1].space { drawn -= 1; columns -= runs[drawn].width; }
        }
        detail_paragraph_row(frame, area, clip, line, runs[start..drawn], columns, row, options);
        row += 1;
        start = end;
    }
    if row == initial_row { row += 1; }
}

fn paragraph(frame: Frame&, area: Rect, lines: const Line[:], options: Paragraph = Paragraph { .. }) {
    let clip = intersect(frame.area, area);
    if clip.width == 0 || clip.height == 0 { return; }
    fill(frame, clip, options.style);
    var row = 0;
    let last = detail_bottom(clip) - area.y + max(options.scroll_y, 0);
    for line in lines {
        if row >= last { break; }
        detail_wrap_line(frame, area, clip, line, options, row);
    }
}

fn paragraph(frame: Frame&, area: Rect, value: const u8[:], options: Paragraph = Paragraph { .. }) {
    let clip = intersect(frame.area, area);
    if clip.width == 0 || clip.height == 0 { return; }
    fill(frame, clip, options.style);
    var row = 0;
    var at = 0;
    let last = detail_bottom(clip) - area.y + max(options.scroll_y, 0);
    while at <= value.len && row < last {
        var end = at;
        while end < value.len && value[end] != '\n' { end += 1; }
        let content_end = if end > at && value[end - 1] == '\r' && end < value.len { end - 1 } else { end };
        let spans = [Span { value[at..content_end], .. }];
        detail_wrap_line(frame, area, clip, Line { spans, .. }, options, row);
        if end == value.len { break; }
        at = end + 1;
    }
}

fn masked_text(frame: Frame&, area: Rect, value: const u8[:], mask: const u8[:] = "•",
               style: Style = Style { .. }) {
    let clip = intersect(frame.area, area);
    if clip.width == 0 || !contains(clip, clip.x, area.y) { return; }
    if mask == "" { return; }
    let glyph = detail_grapheme(mask, 0);
    if glyph.width != 1 || glyph.replace || glyph.end != mask.len { return; }
    var col = area.x as i64;
    var offset = 0;
    while offset < value.len && col < detail_right(clip) {
        if col >= clip.x { detail_put(frame, detail_index(frame.area, col as i32, area.y), mask, 1, style); }
        offset = detail_grapheme(value, offset).end;
        col += 1;
    }
}
