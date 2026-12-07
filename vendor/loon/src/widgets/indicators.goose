namespace loon;

import std;
import src.core.frame;
import src.core.layout;
import src.core.paragraph;
import src.core.style;
import src.core.text;

struct GradientStop { position: f64, color: u32 }
const EMPTY_GRADIENT: GradientStop[0] = [];

struct Gauge {
    style:      Style                 = Style { .. },
    bar:        Style                 = Style { bold: true, .. },
    label:      const u8[:]           = "",
    fractional: bool                  = true,
    gradient:   const GradientStop[:] = EMPTY_GRADIENT[..],
}

fn detail_ratio(value: f64) -> f64 {
    if !(value > 0.0) { return 0.0; }
    return min(value, 1.0);
}

fn detail_gradient_channel(from: u32, to: u32, shift: i32, progress: f64) -> u32 {
    let start = (from >> shift) & 255;
    let end = (to >> shift) & 255;
    return ((start + ((end as f64) - start) * progress + 0.5) as! u32) << shift;
}

fn gradient_color(stops: const GradientStop[:], fraction: f64, fallback: Color = Color.Default) -> Color {
    let position = detail_ratio(fraction);
    var before = -1;
    var after = -1;
    for i in stops.len {
        let value = stops[i].position;
        if !(value >= 0.0 && value <= 1.0) { continue; }
        if value <= position && (before < 0 || value >= stops[before].position) { before = i; }
        if value >= position && (after < 0 || value < stops[after].position) { after = i; }
    }
    if before < 0 && after < 0 { return fallback; }
    if before < 0 { return rgb(stops[after].color); }
    if after < 0 || stops[after].position == stops[before].position { return rgb(stops[before].color); }
    let from = stops[before];
    let to = stops[after];
    let at = (position - from.position) / (to.position - from.position);
    return rgb(detail_gradient_channel(from.color, to.color, 16, at)
               | detail_gradient_channel(from.color, to.color, 8, at) | detail_gradient_channel(from.color, to.color, 0, at));
}

fn detail_gauge_style(options: Gauge, area: Rect, column: i64) -> Style {
    var style = options.bar;
    if options.gradient.len != 0 {
        style.fg = gradient_color(options.gradient, ((column - area.x) as f64) / max(1, area.width - 1), style.fg);
    }
    return style;
}

fn detail_horizontal_block(level: i64) -> const u8[:] {
    let glyphs = [" ", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█"];
    return glyphs[clamp(level, 0, 8)];
}

fn detail_vertical_block(level: i64) -> const u8[:] {
    let glyphs = [" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"];
    return glyphs[clamp(level, 0, 8)];
}

fn gauge(frame: Frame&, area: Rect, fraction: f64, options: Gauge = Gauge { .. }) {
    let clip = intersect(frame.area, area);
    if clip.width == 0 || clip.height == 0 { return; }
    fill(frame, area, options.style);
    let ratio = detail_ratio(fraction);
    let eighths = (ratio * area.width * 8.0) as! i64;
    let whole = eighths / 8;
    let completed = Rect { area.x, area.y, whole as i32, area.height };
    let painted = intersect(clip, completed);
    for col in painted.width {
        let x = painted.x + col;
        let style = detail_gauge_style(options, area, x);
        for row in painted.height { detail_cell(frame, x, painted.y + row, "█", style); }
    }
    let edge = area.x + whole;
    if options.fractional && eighths % 8 != 0 && edge >= clip.x && edge < detail_right(clip) {
        let glyph = detail_horizontal_block(eighths % 8);
        var style = options.style;
        style.fg = detail_gauge_style(options, area, edge).fg;
        for row in clip.height { detail_cell(frame, edge as i32, clip.y + row, glyph, style); }
    }
    let fallback = str((ratio * 100.0 + 0.5) as! i64, "%");
    let label = if options.label == "" { fallback } else { options.label };
    let label_y = (area.y as i64) + area.height / 2;
    if label_y < clip.y || label_y >= detail_bottom(clip) { return; }
    var column = area.x + detail_aligned(Align.Center, area.width, text_width(label));
    var offset = 0;
    while offset < label.len && column < detail_right(clip) {
        let glyph = detail_grapheme(label, offset);
        if column >= clip.x && column + glyph.width <= detail_right(clip) {
            let style = if column < edge { detail_gauge_style(options, area, column) } else { options.style };
            let value = if glyph.replace { "�" } else { label[offset..glyph.end] };
            detail_put(frame, detail_index(frame.area, column as i32, label_y as i32), value, glyph.width, style);
        }
        column += glyph.width;
        offset = glyph.end;
    }
}

struct LineGauge {
    style:          Style       = Style { .. },
    filled:         Style       = Style { bold: true, .. },
    unfilled:       Style       = Style { dim: true, .. },
    label:          const u8[:] = "",
    filled_glyph:   const u8[:] = "━",
    unfilled_glyph: const u8[:] = "─",
}

fn line_gauge(frame: Frame&, area: Rect, fraction: f64, options: LineGauge = LineGauge { .. }) {
    if area.height <= 0 { return; }
    let row = Rect { area.x, area.y, area.width, 1 };
    let clip = intersect(frame.area, row);
    if clip.width == 0 || clip.height == 0 { return; }
    fill(frame, row, options.style);
    let ratio = detail_ratio(fraction);
    let fallback = str((ratio * 100.0 + 0.5) as! i64, "%");
    let label = if options.label == "" { fallback } else { options.label };
    text(frame, row, row.x, row.y, label, options.style);
    let offset = min(text_width(label) + 1, max(area.width, 0));
    let start = area.x + offset;
    let split = start + (ratio * (area.width - offset)) as! i64;
    for i in clip.width {
        let x = clip.x + i;
        if x < start { continue; }
        if x < split { detail_cell(frame, x, row.y, options.filled_glyph, options.filled); }
        else { detail_cell(frame, x, row.y, options.unfilled_glyph, options.unfilled); }
    }
}

enum ScrollbarSide { Left, Right, Top, Bottom }

struct Scrollbar {
    side:        ScrollbarSide = ScrollbarSide.Right,
    track:       const u8[:]   = "",
    thumb:       const u8[:]   = "█",
    start:       const u8[:]   = "",
    end:         const u8[:]   = "",
    style:       Style         = Style { dim: true, .. },
    thumb_style: Style         = Style { .. },
}

struct ScrollbarState {
    content_length:  u32,
    position:        u32 = 0,
    viewport_length: u32 = 0,
}

fn scrollbar(frame: Frame&, area: Rect, state: ScrollbarState, options: Scrollbar = Scrollbar { .. }) {
    if area.width <= 0 || area.height <= 0 || state.content_length == 0 { return; }
    let vertical = options.side == ScrollbarSide.Left || options.side == ScrollbarSide.Right;
    let length = if vertical { area.height } else { area.width };
    let fixed = match options.side {
        Left => area.x as i64,
        Right => detail_right(area) - 1,
        Top => area.y as i64,
        Bottom => detail_bottom(area) - 1,
    };
    let limit = if vertical { frame.area.width } else { frame.area.height };
    if fixed < 0 || fixed >= limit { return; }
    let origin = if vertical { area.y } else { area.x };
    let moving_limit = if vertical { frame.area.height } else { frame.area.width };
    let first = if options.start != "" { 1 } else { 0 };
    let last = if options.end != "" && length > first { 1 } else { 0 };
    let track_length = max(0, length - first - last);
    let content = state.content_length as i64;
    let visible = min(content, if state.viewport_length == 0 { length as i64 } else { state.viewport_length as i64 });
    let thumb = min(track_length, max(1, track_length * visible / content));
    let position = (track_length - thumb) * min(state.position as i64, content - visible) / max(1, content - visible);
    let rail = if options.track != "" { options.track } else if vertical { "│" } else { "─" };
    let from = max(0, -(origin as i64));
    let to = min((moving_limit as i64) - origin, length);
    for i in from..max(from, to) {
        let at = (origin + i) as i32;
        let x = if vertical { fixed as i32 } else { at };
        let y = if vertical { at } else { fixed as i32 };
        if first != 0 && i == 0 { detail_cell(frame, x, y, options.start, options.style); }
        else if last != 0 && i == length - 1 { detail_cell(frame, x, y, options.end, options.style); }
        else if i >= first + position && i < first + position + thumb {
            detail_cell(frame, x, y, options.thumb, options.thumb_style);
        } else { detail_cell(frame, x, y, rail, options.style); }
    }
}

struct SparkBar {
    value:     u64,
    available: bool       = true,
    style:     StylePatch = StylePatch { .. },
}

struct Sparkline {
    style:   Style       = Style { .. },
    maximum: u64         = 0,
    reverse: bool        = false,
    missing: const u8[:] = " ",
}

fn detail_spark_bar(frame: Frame&, area: Rect, x: i32, value: u64, maximum: u64, style: Style) {
    let eighths = (detail_ratio((value as f64) / max(maximum, 1)) * area.height * 8.0) as! i64;
    let clip = intersect(frame.area, area);
    if !contains(clip, x, clip.y) { return; }
    let bottom = detail_bottom(area) - 1;
    for row in clip.height {
        let y = clip.y + row;
        let level = clamp(eighths - (bottom - y) * 8, 0, 8);
        if level > 0 { detail_cell(frame, x, y, detail_vertical_block(level), style); }
    }
}

fn sparkline(frame: Frame&, area: Rect, values: const SparkBar[:], options: Sparkline = Sparkline { .. }) {
    fill(frame, area, options.style);
    let clip = intersect(frame.area, area);
    if clip.width == 0 || clip.height == 0 { return; }
    var maximum = options.maximum;
    if maximum == 0 {
        for bar in values { if bar.available { maximum = max(maximum, bar.value); } }
    }
    for i in clip.width {
        let x = clip.x + i;
        let index = if options.reverse { detail_right(area) - 1 - x } else { (x as i64) - area.x };
        if index >= values.len { continue; }
        let bar = values[index];
        let style = patch_style(options.style, bar.style);
        if bar.available { detail_spark_bar(frame, area, x, bar.value, maximum, style); }
        else if detail_bottom(area) == detail_bottom(clip) {
            detail_cell(frame, x, clip.y + clip.height - 1, options.missing, style);
        }
    }
}

fn sparkline(frame: Frame&, area: Rect, values: const u64[:], options: Sparkline = Sparkline { .. }) {
    var bars: SparkBar[>..] = [];
    for value in values { bars.push(SparkBar { value, .. }); }
    sparkline(frame, area, bars, options);
}

struct Bar {
    value:         u64,
    label:         const u8[:] = "",
    display_value: const u8[:] = "",
    style:         StylePatch  = StylePatch { .. },
}

struct BarGroup {
    bars:  const Bar[:],
    label: const u8[:] = "",
}

struct BarChart {
    direction:   Axis  = Axis.Vertical,
    width:       u16   = 3,
    bar_gap:     u16   = 1,
    group_gap:   u16   = 2,
    maximum:     u64   = 0,
    show_values: bool  = true,
    style:       Style = Style { .. },
    bar_style:   Style = Style { bold: true, .. },
    label_style: Style = Style { .. },
}

fn detail_vertical_bar(frame: Frame&, area: Rect, bar: Bar, maximum: u64, options: BarChart,
                       bar_labels: bool) {
    let labels: i32 = if bar_labels { 1 } else { 0 };
    let plot = inner(area, Insets { bottom: labels, .. });
    let clip = intersect(frame.area, plot);
    let style = patch_style(options.bar_style, bar.style);
    let ratio = detail_ratio((bar.value as f64) / max(maximum, 1));
    for col in clip.width { detail_spark_bar(frame, plot, clip.x + col, bar.value, maximum, style); }
    if options.show_values && plot.height > 0 {
        let number = str(bar.value);
        let value = if bar.display_value == "" { number } else { bar.display_value };
        let y = min(MAX_COORDINATE, detail_bottom(plot) - max(1, (ratio * plot.height + 0.999) as! i64)) as i32;
        let label_area = Rect { plot.x, y, plot.width, 1 };
        let x = min(MAX_COORDINATE, plot.x + detail_aligned(Align.Center, plot.width, text_width(value))) as i32;
        text(frame, label_area, x, y, value, options.label_style);
    }
    if bar_labels && area.height > 0 {
        let y = min(MAX_COORDINATE, detail_bottom(area) - 1) as i32;
        let x = min(MAX_COORDINATE, area.x + detail_aligned(Align.Center, area.width, text_width(bar.label))) as i32;
        text(frame, Rect { area.x, y, area.width, 1 }, x, y, bar.label, options.label_style);
    }
}

fn detail_horizontal_bar(frame: Frame&, area: Rect, bar: Bar, maximum: u64, options: BarChart, labels: i32) {
    let plot = inner(area, Insets { left: labels, .. });
    let clip = intersect(frame.area, plot);
    let style = patch_style(options.bar_style, bar.style);
    let ratio = detail_ratio((bar.value as f64) / max(maximum, 1));
    let eighths = (ratio * plot.width * 8.0) as! i64;
    for row in clip.height {
        let y = clip.y + row;
        for col in clip.width {
            let x = clip.x + col;
            let level = clamp(eighths - ((x as i64) - plot.x) * 8, 0, 8);
            if level > 0 { detail_cell(frame, x, y, detail_horizontal_block(level), style); }
        }
    }
    if labels > 0 {
        text(frame, Rect { area.x, area.y, labels - 1, 1 }, area.x, area.y, bar.label, options.label_style);
    }
    if options.show_values && plot.height > 0 {
        let number = str(bar.value);
        let value = if bar.display_value == "" { number } else { bar.display_value };
        let end = min(detail_right(plot), plot.x + eighths / 8);
        let x = min(MAX_COORDINATE, max(end - text_width(value), plot.x)) as i32;
        text(frame, plot, x, plot.y, value, options.label_style);
    }
}

fn bar_chart(frame: Frame&, area: Rect, groups: const BarGroup[:], options: BarChart = BarChart { .. }) {
    fill(frame, area, options.style);
    let clip = intersect(frame.area, area);
    if clip.width == 0 || clip.height == 0 || options.width == 0 { return; }
    var maximum = options.maximum;
    var labels = 0;
    var group_labels = false;
    for group in groups {
        group_labels = group_labels || group.label != "";
        for bar in group.bars {
            if options.maximum == 0 { maximum = max(maximum, bar.value); }
            labels = max(labels, text_width(bar.label));
        }
    }
    let vertical = options.direction == Axis.Vertical;
    let label_space = if labels > 0 { min(labels + 1, area.width / 2) as i32 } else { 0 };
    let limit = if vertical { area.width as i64 } else { area.height as i64 };
    var at = 0;
    for group in groups {
        if group.bars.len == 0 || at >= limit { continue; }
        let start = at;
        if !vertical && group.label != "" {
            let y = min(MAX_COORDINATE, area.y + at) as i32;
            text(frame, area, area.x, y, group.label, options.label_style);
            at += 1;
        }
        for index in group.bars.len {
            if at >= limit { break; }
            let size = min(options.width as i64, limit - at) as i32;
            if vertical {
                let x = min(MAX_COORDINATE, area.x + at) as i32;
                let bar_area = Rect { x, area.y, size, area.height - (if group_labels { 1 } else { 0 }) };
                detail_vertical_bar(frame, bar_area, group.bars[index], maximum, options, labels > 0);
            } else {
                let y = min(MAX_COORDINATE, area.y + at) as i32;
                detail_horizontal_bar(frame, Rect { area.x, y, area.width, size }, group.bars[index], maximum, options, label_space);
            }
            at += size;
            if index + 1 < group.bars.len { at += options.bar_gap; }
        }
        if vertical && group.label != "" {
            let x = min(MAX_COORDINATE, area.x + start) as i32;
            let y = min(MAX_COORDINATE, detail_bottom(area) - 1) as i32;
            let width = min(at, limit) - start;
            let label_x = min(MAX_COORDINATE, x + detail_aligned(Align.Center, width, text_width(group.label))) as i32;
            text(frame, Rect { x, y, width as i32, 1 }, label_x, y, group.label, options.label_style);
        }
        at += options.group_gap;
    }
}

fn bar_chart(frame: Frame&, area: Rect, bars: const Bar[:], options: BarChart = BarChart { .. }) {
    bar_chart(frame, area, [BarGroup { bars, .. }], options);
}
