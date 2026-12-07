namespace loon;

import std;
import math;
import base64;
import .coastline_data;
import src.core.frame;
import src.core.layout;
import src.core.style;

struct PlotPoint { x: f64, y: f64 }
struct PlotBounds { x_min: f64, x_max: f64, y_min: f64, y_max: f64 }
enum Marker { Dot, Block, Bar, HalfBlock, Braille }

struct RasterCell {
    mask:      u8    = 0,
    primary:   Style = Style { .. },
    secondary: Style = Style { .. },
}

root struct Canvas {
    width:        i32             = 0,
    height:       i32             = 0,
    pixel_width:  i32             = 1,
    pixel_height: i32             = 1,
    bounds:       PlotBounds      = PlotBounds { 0.0, 1.0, 0.0, 1.0 },
    marker:       Marker          = Marker.Braille,
    cells:        RasterCell[>..] = [],
}

fn detail_valid_bounds(b: PlotBounds) -> bool {
    is_finite(b.x_min) && is_finite(b.x_max - b.x_min) && b.x_max > b.x_min
        && is_finite(b.y_min) && is_finite(b.y_max - b.y_min) && b.y_max > b.y_min
}

fn canvas_begin(canvas: Canvas&, width: i32, height: i32, bounds: PlotBounds,
                marker: Marker = Marker.Braille) -> bool {
    let count = (width as i64) * height;
    if width < 0 || height < 0 || width > MAX_FRAME_DIMENSION || height > MAX_FRAME_DIMENSION
        || count > MAX_FRAME_CELLS || !detail_valid_bounds(bounds) { return false; }
    canvas.width = width;
    canvas.height = height;
    canvas.pixel_width = if marker == Marker.Braille { 2 } else { 1 };
    canvas.pixel_height = match marker { Braille => 4, HalfBlock => 2, Bar => 8, _ => 1 };
    canvas.bounds = bounds;
    canvas.marker = marker;
    canvas.cells.clear();
    for i in count { canvas.cells.push(RasterCell { .. }); }
    return true;
}

fn canvas_clear(canvas: Canvas&) {
    for i in canvas.cells.len { canvas.cells[i] = RasterCell { .. }; }
}

fn detail_raster_point(canvas: const Canvas&, point: PlotPoint) -> Point {
    let b = canvas.bounds;
    let columns = max(0, canvas.width * canvas.pixel_width - 1);
    let rows = max(0, canvas.height * canvas.pixel_height - 1);
    let x = clamp((point.x - b.x_min) / (b.x_max - b.x_min), 0.0, 1.0);
    let y = clamp((b.y_max - point.y) / (b.y_max - b.y_min), 0.0, 1.0);
    return Point { (x * columns + 0.5) as! i32, (y * rows + 0.5) as! i32 };
}

fn detail_pixel(canvas: Canvas&, x: i32, y: i32, style: Style) {
    let col = x / canvas.pixel_width;
    let row = y / canvas.pixel_height;
    let index = (row as i64) * canvas.width + col;
    let dx = x % canvas.pixel_width;
    let dy = y % canvas.pixel_height;
    let braille: u8[8] = [1, 8, 2, 16, 4, 32, 64, 128];
    let bit:     u8    = if canvas.marker == Marker.Braille { braille[dy * 2 + dx] } else { (1 << dy) as u8 };
    canvas.cells[index].mask |= bit;
    if canvas.marker == Marker.HalfBlock && dy == 1 { canvas.cells[index].secondary = style; }
    else { canvas.cells[index].primary = style; }
}

fn canvas_point(canvas: Canvas&, point: PlotPoint, style: Style = Style { .. }) {
    let b = canvas.bounds;
    if canvas.width == 0 || canvas.height == 0 || !(point.x >= b.x_min && point.x <= b.x_max
        && point.y >= b.y_min && point.y <= b.y_max) { return; }
    let pixel = detail_raster_point(canvas, point);
    detail_pixel(canvas, pixel.x, pixel.y, style);
}

fn canvas_points(canvas: Canvas&, points: const PlotPoint[:], style: Style = Style { .. }) {
    for point in points { canvas_point(canvas, point, style); }
}

fn detail_clip_axis(start: f64, delta: f64, lo: f64, hi: f64, enter: f64&, exit: f64&) -> bool {
    if delta == 0.0 { return start >= lo && start <= hi; }
    let first = (lo - start) / delta;
    let last = (hi - start) / delta;
    enter = max(min(first, last), enter);
    exit = min(max(first, last), exit);
    return enter <= exit;
}

fn detail_raster_line(canvas: Canvas&, start: Point, end: Point, style: Style) {
    var x = start.x;
    var y = start.y;
    let dx = abs(end.x - x);
    let dy = -abs(end.y - y);
    let sx: i32 = if x < end.x { 1 } else { -1 };
    let sy: i32 = if y < end.y { 1 } else { -1 };
    var error = dx + dy;
    loop {
        detail_pixel(canvas, x, y, style);
        if x == end.x && y == end.y { break; }
        let twice = 2 * error;
        if twice >= dy { error += dy; x += sx; }
        if twice <= dx { error += dx; y += sy; }
    }
}

fn canvas_line(canvas: Canvas&, start: PlotPoint, end: PlotPoint, style: Style = Style { .. }) {
    if canvas.width == 0 || canvas.height == 0 { return; }
    let dx = end.x - start.x;
    let dy = end.y - start.y;
    if !is_finite(dx) || !is_finite(dy) { return; }
    let b = canvas.bounds;
    var enter = 0.0;
    var exit = 1.0;
    if !detail_clip_axis(start.x, dx, b.x_min, b.x_max, enter, exit)
        || !detail_clip_axis(start.y, dy, b.y_min, b.y_max, enter, exit) { return; }
    let first = detail_raster_point(canvas, PlotPoint { start.x + enter * dx, start.y + enter * dy });
    let last = detail_raster_point(canvas, PlotPoint { start.x + exit * dx, start.y + exit * dy });
    detail_raster_line(canvas, first, last, style);
}

fn canvas_rectangle(canvas: Canvas&, a: PlotPoint, b: PlotPoint, style: Style = Style { .. }) {
    let top = PlotPoint { b.x, a.y };
    let bottom = PlotPoint { a.x, b.y };
    canvas_line(canvas, a, top, style);
    canvas_line(canvas, top, b, style);
    canvas_line(canvas, b, bottom, style);
    canvas_line(canvas, bottom, a, style);
}

fn canvas_circle(canvas: Canvas&, center: PlotPoint, radius: f64, style: Style = Style { .. }) {
    if !is_finite(radius) || radius < 0.0 || canvas.width == 0 || canvas.height == 0 { return; }
    if radius == 0.0 { canvas_point(canvas, center, style); return; }
    let points = clamp((canvas.width + canvas.height) * 2, 24, 4096);
    let turn = 6.283185307179586;
    var previous = PlotPoint { center.x + radius, center.y };
    for index in 1..points + 1 {
        let step = turn * index / points;
        let next = PlotPoint { center.x + cos(step) * radius, center.y + sin(step) * radius };
        canvas_line(canvas, previous, next, style);
        previous = next;
    }
}

enum MapDetail { Low, High }

fn detail_map_word(packed: const u8[:], at: i64) -> i16 {
    return (((packed[at] as u16) << 8) | packed[at + 1]) as! i16;
}

fn canvas_map(canvas: Canvas&, detail: MapDetail = MapDetail.Low, style: Style = Style { .. }) {
    var packed: u8[>..] = [];
    let source = if detail == MapDetail.High { COASTLINE_HIGH[..] } else { COASTLINE_LOW[..] };
    for token in source { assert(base64::decode(packed, token)); }
    var previous = PlotPoint { 0.0, 0.0 };
    var connect = false;
    for index in packed.len / 4 {
        let at = index * 4;
        let x = detail_map_word(packed, at);
        if x == 32767 { connect = false; continue; }
        let y = detail_map_word(packed, at + 2);
        let point = PlotPoint { x / 32.0, y / 32.0 };
        if connect && abs(previous.x - point.x) <= 180.0 { canvas_line(canvas, previous, point, style); }
        else { canvas_point(canvas, point, style); }
        connect = true;
        previous = point;
    }
}

fn render_canvas(frame: Frame&, area: Rect, canvas: const Canvas&) {
    let bounds = Rect { area.x, area.y, min(area.width, canvas.width), min(area.height, canvas.height) };
    let clip = intersect(frame.area, bounds);
    if clip.width == 0 || clip.height == 0 { return; }
    var encoded: u8[>..] = [];
    for row in clip.height {
        let y = clip.y + row;
        for col in clip.width {
            let x = clip.x + col;
            let cell = canvas.cells[((y as i64) - area.y) * canvas.width + ((x as i64) - area.x)];
            if cell.mask == 0 { continue; }
            let index = detail_index(frame.area, x, y);
            match canvas.marker {
                Braille => {
                    encoded.clear();
                    push_utf8(encoded, (cell.mask as i64) + 0x2800);
                    detail_put(frame, index, encoded, 1, cell.primary);
                },
                Dot => { detail_put(frame, index, "•", 1, cell.primary); },
                Block => { detail_put(frame, index, "█", 1, cell.primary); },
                Bar => {
                    var height = 8;
                    while (cell.mask & (1 << (8 - height))) == 0 { height -= 1; }
                    let bars = [" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"];
                    detail_put(frame, index, bars[height], 1, cell.primary);
                },
                HalfBlock => {
                    if cell.mask == 2 { detail_put(frame, index, "▄", 1, cell.secondary); }
                    else {
                        var style = cell.primary;
                        if cell.mask == 3 { style.bg = cell.secondary.fg; }
                        detail_put(frame, index, "▀", 1, style);
                    }
                },
            }
        }
    }
}

fn canvas_label(frame: Frame&, area: Rect, canvas: const Canvas&, point: PlotPoint,
                label: const u8[:], style: Style = Style { .. }) {
    let b = canvas.bounds;
    if !(point.x >= b.x_min && point.x <= b.x_max && point.y >= b.y_min && point.y <= b.y_max) { return; }
    let pixel = detail_raster_point(canvas, point);
    let x = area.x + (pixel.x / canvas.pixel_width) as i64;
    let y = area.y + (pixel.y / canvas.pixel_height) as i64;
    if x <= MAX_COORDINATE && y <= MAX_COORDINATE { text(frame, area, x as i32, y as i32, label, style); }
}

fn canvas_layer(frame: Frame&, area: Rect, canvas: Canvas&) {
    render_canvas(frame, area, canvas);
    canvas_clear(canvas);
}
