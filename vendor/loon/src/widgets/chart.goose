namespace loon;

import std;
import math;
import .canvas;
import src.core.frame;
import src.core.layout;
import src.core.paragraph;
import src.core.style;
import src.core.text;

enum GraphType { Scatter, Line, Bar, Area }
enum Legend { None, TopLeft, Top, TopRight, Left, Right, BottomLeft, Bottom, BottomRight }

struct AxisTick { value: f64, label: const u8[:] }

const EMPTY_AXIS_TICKS: AxisTick[0] = [];

struct ChartAxis {
    min:   f64               = 0.0,
    max:   f64               = 1.0,
    title: const u8[:]       = "",
    ticks: const AxisTick[:] = EMPTY_AXIS_TICKS[..],
    style: Style             = Style { .. },
}

struct Dataset {
    points:   const PlotPoint[:],
    label:    const u8[:] = "",
    marker:   Marker      = Marker.Braille,
    graph:    GraphType   = GraphType.Scatter,
    style:    Style       = Style { .. },
    baseline: f64         = 0.0,
}

struct Chart {
    style:         Style      = Style { .. },
    x:             ChartAxis  = ChartAxis { .. },
    y:             ChartAxis  = ChartAxis { .. },
    axes:          bool       = true,
    legend:        Legend     = Legend.TopRight,
    legend_style:  Style      = Style { .. },
    legend_width:  Constraint = Constraint.Ratio { 1, 2 },
    legend_height: Constraint = Constraint.Ratio { 1, 2 },
}

fn detail_area_segment(canvas: Canvas&, a: PlotPoint, b: PlotPoint, baseline: f64, style: Style) {
    let dx = b.x - a.x;
    let dy = b.y - a.y;
    if !is_finite(dx) || !is_finite(dy) { return; }
    let bounds = canvas.bounds;
    if dx == 0.0 {
        canvas_line(canvas, a, PlotPoint { a.x, baseline }, style);
        canvas_line(canvas, b, PlotPoint { b.x, baseline }, style);
        return;
    }
    var enter = 0.0;
    var exit = 1.0;
    if !detail_clip_axis(a.x, dx, bounds.x_min, bounds.x_max, enter, exit) { return; }
    let first = detail_raster_point(canvas, PlotPoint { a.x + enter * dx, baseline });
    let last = detail_raster_point(canvas, PlotPoint { a.x + exit * dx, baseline });
    let columns = max(1, canvas.width * canvas.pixel_width - 1);
    for col in min(first.x, last.x)..max(first.x, last.x) + 1 {
        let x = bounds.x_min + (bounds.x_max - bounds.x_min) * ((col as f64) / columns);
        let t = clamp((x - a.x) / dx, enter, exit);
        let y = a.y + t * dy;
        canvas_line(canvas, PlotPoint { x, baseline }, PlotPoint { x, y }, style);
    }
}

fn detail_chart_dataset(canvas: Canvas&, data: Dataset) {
    let bounds = canvas.bounds;
    let baseline = if is_finite(data.baseline) { clamp(data.baseline, bounds.y_min, bounds.y_max) }
                   else { bounds.y_min };
    for i in data.points.len {
        let at = data.points[i];
        match data.graph {
            Scatter => { canvas_point(canvas, at, data.style); },
            Line => {
                if i == 0 { canvas_point(canvas, at, data.style); }
                else { canvas_line(canvas, data.points[i - 1], at, data.style); }
            },
            Bar => { canvas_line(canvas, PlotPoint { at.x, baseline }, at, data.style); },
            Area => {
                if i == 0 { canvas_line(canvas, PlotPoint { at.x, baseline }, at, data.style); }
                else { detail_area_segment(canvas, data.points[i - 1], at, baseline, data.style); }
            },
        }
    }
}

fn detail_chart_axes(frame: Frame&, area: Rect, plot: Rect, options: Chart, y_labels: i32) {
    let x_axis = plot.x - 1;
    let y_axis = detail_bottom(plot);
    let clip = intersect(frame.area, area);
    if x_axis >= clip.x && x_axis < detail_right(clip) {
        let sides = intersect(clip, Rect { x_axis, plot.y, 1, plot.height });
        for row in sides.height { detail_cell(frame, x_axis, sides.y + row, "│", options.y.style); }
    }
    if y_axis >= clip.y && y_axis < detail_bottom(clip) {
        let line = intersect(clip, Rect { plot.x, y_axis as i32, plot.width, 1 });
        for col in line.width { detail_cell(frame, line.x + col, line.y, "─", options.x.style); }
        if contains(clip, x_axis, y_axis as i32) { detail_cell(frame, x_axis, y_axis as i32, "└", options.x.style); }
    }
    for tick in options.y.ticks {
        if !(tick.value >= options.y.min && tick.value <= options.y.max) { continue; }
        let dy = (options.y.max - tick.value) / (options.y.max - options.y.min);
        let y = min(MAX_COORDINATE, plot.y + (dy * max(0, plot.height - 1) + 0.5) as! i64) as i32;
        let band = Rect { area.x, y, y_labels, 1 };
        let x = min(MAX_COORDINATE, band.x + detail_aligned(Align.Right, band.width, text_width(tick.label))) as i32;
        text(frame, band, x, y, tick.label, options.y.style);
    }
    if options.x.ticks.len > 0 && y_axis + 1 < detail_bottom(clip) && y_axis + 1 >= clip.y {
        let label_row = (y_axis + 1) as i32;
        var previous_end = plot.x as i64;
        for tick in options.x.ticks {
            if !(tick.value >= options.x.min && tick.value <= options.x.max) { continue; }
            let dx = (tick.value - options.x.min) / (options.x.max - options.x.min);
            let x = plot.x + (dx * max(0, plot.width - 1) + 0.5) as! i64;
            let width = text_width(tick.label);
            let start = max(plot.x as i64, min(x - width / 2, detail_right(plot) - width));
            if start >= previous_end && start <= MAX_COORDINATE && start + width <= detail_right(plot) {
                text(frame, Rect { plot.x, label_row, plot.width, 1 }, start as i32, label_row, tick.label, options.x.style);
                previous_end = start + width;
            }
        }
    }
}

fn detail_chart_legend(frame: Frame&, plot: Rect, datasets: const Dataset[:], options: Chart) {
    if options.legend == Legend.None { return; }
    var count = 0;
    var width = 0;
    for data in datasets {
        if data.label != "" { count += 1; width = max(width, text_width(data.label)); }
    }
    let columns, _, _ = detail_constraint(options.legend_width, plot.width);
    let rows, _, _ = detail_constraint(options.legend_height, plot.height);
    if count == 0 || count > min(rows, plot.height) || width + 2 > min(columns, plot.width) { return; }
    let align = match options.legend {
        TopLeft, Left, BottomLeft => Align.Left,
        Top, Bottom => Align.Center,
        _ => Align.Right,
    };
    let x = min(MAX_COORDINATE, plot.x + detail_aligned(align, plot.width, width + 2)) as i32;
    let y_offset = match options.legend {
        BottomLeft, Bottom, BottomRight => plot.height - count,
        Left, Right => (plot.height - count) / 2,
        _ => 0,
    };
    var y = plot.y + y_offset;
    let area = Rect { x, y as i32, (width + 2) as i32, count as i32 };
    fill(frame, area, options.legend_style);
    for data in datasets {
        if data.label != "" {
            text(frame, area, x, y as i32, "•", data.style);
            if x <= MAX_COORDINATE - 2 { text(frame, area, x + 2, y as i32, data.label, options.legend_style); }
            y += 1;
        }
    }
}

fn chart(frame: Frame&, area: Rect, datasets: const Dataset[:], options: Chart = Chart { .. }) {
    let clip = intersect(frame.area, area);
    if clip.width == 0 || clip.height == 0 { return; }
    fill(frame, area, options.style);
    let bounds = PlotBounds { options.x.min, options.x.max, options.y.min, options.y.max };
    if !detail_valid_bounds(bounds) { return; }
    var labels = 0;
    for tick in options.y.ticks { labels = max(labels, text_width(tick.label)); }
    let y_labels = if options.axes { min(labels, area.width / 3) as i32 } else { 0 };
    let axes:     i32 = if options.axes { 1 } else { 0 };
    let top:      i32 = if options.y.title == "" { 0 } else { 1 };
    let x_labels: i32 = if options.axes && options.x.ticks.len > 0 { 1 } else { 0 };
    let title:    i32 = if options.x.title == "" { 0 } else { 1 };
    let plot = inner(area, Insets { y_labels + axes, top, 0, axes + x_labels + title });
    if options.y.title != "" { text(frame, area, area.x, area.y, options.y.title, options.y.style); }
    if options.x.title != "" {
        let x = min(MAX_COORDINATE, area.x + detail_aligned(Align.Right, area.width, text_width(options.x.title))) as i32;
        let y = min(MAX_COORDINATE, detail_bottom(area) - 1) as i32;
        text(frame, area, x, y, options.x.title, options.x.style);
    }
    if plot.width <= 0 || plot.height <= 0 { return; }
    var canvas = Canvas { .. };
    for data in datasets {
        if !canvas_begin(canvas, plot.width, plot.height, bounds, data.marker) { break; }
        detail_chart_dataset(canvas, data);
        render_canvas(frame, plot, canvas);
    }
    if options.axes { detail_chart_axes(frame, area, plot, options, y_labels); }
    detail_chart_legend(frame, plot, datasets, options);
}
