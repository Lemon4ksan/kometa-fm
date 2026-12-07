namespace loon;

import std;
import src.core.layout;
import src.core.frame;
import src.core.style;
import src.core.paragraph;
import src.core.text;

enum BorderKind { Plain, Rounded, Double, Heavy, Ascii, QuadrantInside, QuadrantOutside, Empty }

struct Edges {
    left:   bool = true,
    top:    bool = true,
    right:  bool = true,
    bottom: bool = true,
}

struct BorderGlyphs {
    horizontal:   const u8[:],
    vertical:     const u8[:],
    top_left:     const u8[:],
    top_right:    const u8[:],
    bottom_left:  const u8[:],
    bottom_right: const u8[:],
}

enum BorderJoin { Replace, Merge }

struct Border {
    style: Style      = Style { .. },
    edges: Edges      = Edges { .. },
    kind:  BorderKind = BorderKind.Plain,
    join:  BorderJoin = BorderJoin.Replace,
}

struct Title {
    text:   const u8[:],
    align:  Align = Align.Left,
    bottom: bool  = false,
    style:  Style = Style { .. },
}

struct Block {
    style:   Style  = Style { .. },
    border:  Border = Border { .. },
    padding: Insets = Insets { .. },
}

fn detail_edge(value: bool) -> i32 { if value { 1 } else { 0 } }

fn detail_border_glyphs(kind: BorderKind) -> BorderGlyphs {
    match kind {
        Plain => BorderGlyphs { "─", "│", "┌", "┐", "└", "┘" },
        Rounded => BorderGlyphs { "─", "│", "╭", "╮", "╰", "╯" },
        Double => BorderGlyphs { "═", "║", "╔", "╗", "╚", "╝" },
        Heavy => BorderGlyphs { "━", "┃", "┏", "┓", "┗", "┛" },
        Ascii => BorderGlyphs { "-", "|", "+", "+", "+", "+" },
        QuadrantInside => BorderGlyphs { "▄", "▐", "▗", "▖", "▝", "▘" },
        QuadrantOutside => BorderGlyphs { "▀", "▌", "▛", "▜", "▙", "▟" },
        Empty => BorderGlyphs { " ", " ", " ", " ", " ", " " },
    }
}

fn detail_border_mask(glyph: const u8[:]) -> i64 {
    let connections = [" ", "╵", "╴", "┘", "╷", "│", "┐", "┤", "╶", "└", "─", "┴", "┌", "├", "┬", "┼"];
    for i in 1..connections.len {
        if connections[i] == glyph { return i; }
    }
    if glyph == "╭" { return 12; }
    if glyph == "╮" { return 6; }
    if glyph == "╰" { return 9; }
    if glyph == "╯" { return 3; }
    return 0;
}

fn detail_border_cell(frame: Frame&, x: i32, y: i32, glyph: const u8[:], border: Border) {
    if border.join == BorderJoin.Merge {
        let before = detail_border_mask(glyph_at(frame, x, y));
        let after = detail_border_mask(glyph);
        if before != 0 && after != 0 && before != after {
            let connections = [" ", "╵", "╴", "┘", "╷", "│", "┐", "┤", "╶", "└", "─", "┴", "┌", "├", "┬", "┼"];
            detail_put(frame, detail_index(frame.area, x, y), connections[before | after], 1, border.style);
            return;
        }
    }
    text(frame, Rect { x, y, 1, 1 }, x, y, glyph, border.style);
}

fn draw_border(frame: Frame&, area: Rect, border: Border = Border { .. }) {
    draw_border(frame, area, border, detail_border_glyphs(border.kind));
}

fn draw_border(frame: Frame&, area: Rect, border: Border, glyphs: BorderGlyphs) {
    let clip = intersect(frame.area, area);
    let right = detail_right(area) - 1;
    let bottom = detail_bottom(area) - 1;
    let edges = border.edges;
    for row in clip.height {
        let y = clip.y + row;
        let top_side = y == area.y && edges.top;
        let bottom_side = y == bottom && edges.bottom;
        if top_side || bottom_side {
            for col in clip.width {
                let x = clip.x + col;
                var glyph = glyphs.horizontal;
                if edges.left && x == area.x { glyph = if top_side { glyphs.top_left } else { glyphs.bottom_left }; }
                else if edges.right && x == right { glyph = if top_side { glyphs.top_right } else { glyphs.bottom_right }; }
                detail_border_cell(frame, x, y, glyph, border);
            }
        } else {
            if edges.left && contains(clip, area.x, y) {
                detail_border_cell(frame, area.x, y, glyphs.vertical, border);
            }
            if edges.right && (!edges.left || right != area.x) && right >= clip.x && right < detail_right(clip) {
                detail_border_cell(frame, right as i32, y, glyphs.vertical, border);
            }
        }
    }
}

fn detail_draw_titles(frame: Frame&, top: Rect, bottom: Rect, titles: const Title[:], on_bottom: bool) {
    let area = if on_bottom { bottom } else { top };
    if area.width <= 0 || area.height == 0 { return; }
    for aligned in [Align.Left, Align.Center, Align.Right] {
        var width = 0;
        var count = 0;
        for title in titles {
            let mode = if title.align == Align.Inherit { Align.Left } else { title.align };
            if title.bottom == on_bottom && mode == aligned && title.text != "" {
                width += text_width(title.text);
                count += 1;
            }
        }
        let start = area.x + detail_aligned(aligned, area.width, width + max(0, count - 1));
        var x = start;
        for title in titles {
            let mode = if title.align == Align.Inherit { Align.Left } else { title.align };
            if x >= detail_right(area) || x > MAX_COORDINATE { break; }
            if title.bottom == on_bottom && mode == aligned && title.text != "" {
                text(frame, area, x as i32, area.y, title.text, title.style);
                x += text_width(title.text) + 1;
            }
        }
    }
}

fn draw_block(frame: Frame&, area: Rect, options: Block = Block { .. }, titles: const Title[:] = []) -> Rect {
    let edges = options.border.edges;
    if options.border.join == BorderJoin.Merge {
        let inset = Insets { detail_edge(edges.left), detail_edge(edges.top),
                            detail_edge(edges.right), detail_edge(edges.bottom) };
        fill(frame, inner(area, inset), options.style);
    } else { fill(frame, area, options.style); }
    draw_border(frame, area, options.border);
    var top = edges.top;
    var bottom = edges.bottom;
    for title in titles {
        if title.text == "" { continue; }
        if title.bottom { bottom = true; }
        else { top = true; }
    }
    let middle = inner(area, Insets { left: detail_edge(edges.left), right: detail_edge(edges.right), .. });
    if area.height > 0 {
        let top_line = Rect { middle.x, area.y, middle.width, 1 };
        let last = min(detail_bottom(area) - 1, MAX_COORDINATE) as i32;
        let bottom_line = Rect { middle.x, last, middle.width, 1 };
        detail_draw_titles(frame, top_line, bottom_line, titles, false);
        if area.height > 1 || !top { detail_draw_titles(frame, top_line, bottom_line, titles, true); }
    }
    return inner(inner(area, Insets { detail_edge(edges.left), detail_edge(top), detail_edge(edges.right), detail_edge(bottom) }),
                 options.padding);
}

fn shadow(frame: Frame&, area: Rect, offset: Point = Point { 1, 1 },
          style: StylePatch = StylePatch { dim: Toggle.On, .. }) {
    let x = clamp((area.x as i64) + offset.x, -2147483648, MAX_COORDINATE) as i32;
    let y = clamp((area.y as i64) + offset.y, -2147483648, MAX_COORDINATE) as i32;
    let displaced = intersect(frame.area, Rect { x, y, area.width, area.height });
    for row in displaced.height {
        let at = displaced.y + row;
        if at < area.y || at >= detail_bottom(area) {
            style_area(frame, Rect { displaced.x, at, displaced.width, 1 }, style);
        } else {
            let left = clamp((area.x as i64) - displaced.x, 0, displaced.width) as i32;
            let right = clamp(detail_right(area) - displaced.x, 0, displaced.width) as i32;
            style_area(frame, Rect { displaced.x, at, left, 1 }, style);
            style_area(frame, Rect { displaced.x + right, at, displaced.width - right, 1 }, style);
        }
    }
}

fn border(frame: Frame&, area: Rect, style: Style = Style { .. }) {
    draw_border(frame, area, Border { style, .. });
}

fn panel(frame: Frame&, area: Rect, title: const u8[:] = "", style: Style = Style { .. }) -> Rect {
    return draw_block(frame, area, Block { style: style, border: Border { style, .. }, .. },
                 [Title { text: title, style: style, .. }]);
}
