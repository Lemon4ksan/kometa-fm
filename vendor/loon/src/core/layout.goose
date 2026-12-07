namespace loon;

import std;

const MAX_COORDINATE = 2147483647;

struct Rect {
    x:      i32 = 0,
    y:      i32 = 0,
    width:  i32 = 0,
    height: i32 = 0,
}

enum Axis { Horizontal, Vertical }

struct Track {
    size:     u16,
    flexible: bool,
}

fn fixed(cells: u16) -> Track { Track { cells, false } }
fn flex(weight: u16 = 1) -> Track { Track { weight, true } }

fn detail_right(area: Rect) -> i64 { (area.x as i64) + max(area.width, 0) }
fn detail_bottom(area: Rect) -> i64 { (area.y as i64) + max(area.height, 0) }

fn contains(area: Rect, x: i32, y: i32) -> bool {
    x >= area.x && y >= area.y && x < detail_right(area) && y < detail_bottom(area)
}

fn intersect(a: Rect, b: Rect) -> Rect {
    let x = max(a.x, b.x);
    let y = max(a.y, b.y);
    let right = min(detail_right(a), detail_right(b));
    let bottom = min(detail_bottom(a), detail_bottom(b));
    return Rect { x, y, max(0, right - x) as i32, max(0, bottom - y) as i32 };
}

fn inset(area: Rect, horizontal: i32 = 1, vertical: i32 = 1) -> Rect {
    let width = max(area.width, 0);
    let height = max(area.height, 0);
    let dx = min(max(horizontal, 0), width);
    let dy = min(max(vertical, 0), height);
    let x = min(MAX_COORDINATE, (area.x as i64) + dx) as i32;
    let y = min(MAX_COORDINATE, (area.y as i64) + dy) as i32;
    return Rect { x, y, max(0, width - dx - dx), max(0, height - dy - dy) };
}

// Fixed tracks claim space in order. Flexible tracks divide the remainder,
// carrying fractional cells forward so the last track uses the last cell.
fn split(area: Rect, axis: Axis, tracks: const Track[:], out: Rect[>..]&) {
    out.clear();
    let horizontal = axis == Axis.Horizontal;
    let origin = (if horizontal { area.x } else { area.y }) as i64;
    let length = max(0, (if horizontal { area.width } else { area.height }) as i64);
    var fixed_left = min(length, (MAX_COORDINATE) - origin + 1);
    let total = fixed_left;
    var weight = 0;
    for track in tracks {
        if track.flexible { weight += track.size; }
        else { fixed_left -= min(fixed_left, track.size); }
    }
    let flexible_space = fixed_left;
    fixed_left = total - flexible_space;
    var position = origin;
    var carry = 0;
    for track in tracks {
        var cells = 0;
        if !track.flexible {
            cells = min(track.size as i64, fixed_left);
            fixed_left -= cells;
        } else if weight > 0 {
            let share = flexible_space * track.size + carry;
            cells = share / weight;
            carry = share % weight;
        }
        let at = min(position, MAX_COORDINATE) as i32;
        let size = cells as i32;
        if horizontal { out.push(Rect { at, area.y, size, max(area.height, 0) }); }
        else { out.push(Rect { area.x, at, max(area.width, 0), size }); }
        position += cells;
    }
}

struct Insets {
    left:   i32 = 0,
    top:    i32 = 0,
    right:  i32 = 0,
    bottom: i32 = 0,
}

fn inner(area: Rect, padding: Insets) -> Rect {
    let width = max(area.width, 0);
    let height = max(area.height, 0);
    let left = clamp(padding.left, 0, width);
    let top = clamp(padding.top, 0, height);
    let x = min(MAX_COORDINATE, (area.x as i64) + left) as i32;
    let y = min(MAX_COORDINATE, (area.y as i64) + top) as i32;
    return Rect { x, y, max(0, width - left - max(0, padding.right)),
                        max(0, height - top - max(0, padding.bottom)) };
}

fn union(a: Rect, b: Rect) -> Rect {
    if a.width <= 0 || a.height <= 0 { return b; }
    if b.width <= 0 || b.height <= 0 { return a; }
    let x = min(a.x, b.x);
    let y = min(a.y, b.y);
    return Rect { x, y, min(MAX_COORDINATE, max(detail_right(a), detail_right(b)) - x) as i32,
                        min(MAX_COORDINATE, max(detail_bottom(a), detail_bottom(b)) - y) as i32 };
}

enum Constraint {
    Min { cells: u32 },
    Max { cells: u32 },
    Length { cells: u32 },
    Percentage { percent: u16 },
    Ratio { numerator: u32, denominator: u32 },
    Fill { weight: u16 },
}

enum Justify { Start, End, Center, Legacy, SpaceBetween, SpaceAround, SpaceEvenly }

struct Layout {
    margin:  Insets  = Insets { .. },
    spacing: i32     = 0,
    justify: Justify = Justify.Start,
}

fn detail_axis_rect(area: Rect, axis: Axis, position: i64, size: i64) -> Rect {
    let at = min(position, MAX_COORDINATE) as i32;
    if axis == Axis.Horizontal { return Rect { at, area.y, size as i32, max(area.height, 0) }; }
    return Rect { area.x, at, max(area.width, 0), size as i32 };
}

fn detail_constraint(c: Constraint, length: i64) -> i64, i32, i64 {
    match c {
        Min rule => { return rule.cells, 0, 1; },
        Max rule => { return rule.cells, 1, 0; },
        Length rule => { return rule.cells, 2, 0; },
        Percentage rule => { return length * rule.percent / 100, 3, 0; },
        Ratio rule => { return length * rule.numerator / max(rule.denominator, 1), 4, 0; },
        Fill rule => { return 0, 5, rule.weight; },
    }
}

fn detail_justify(justify: Justify, slack: i64, index: i64, count: i64) -> i64 {
    match justify {
        End => slack,
        Center => slack / 2,
        SpaceBetween => if count < 2 { 0 } else { slack * index / (count - 1) },
        SpaceAround => slack * (index * 2 + 1) / (count * 2),
        SpaceEvenly => slack * (index + 1) / (count + 1),
        _ => 0,
    }
}

// Constraints reserve available cells in priority order, with stable input order
// within each priority. Min and Fill tracks share leftover cells by weight.
fn arrange(area: Rect, axis: Axis, constraints: const Constraint[:], out: Rect[>..]&,
           options: Layout = Layout { .. }) {
    out.clear();
    let count = constraints.len;
    if count == 0 { return; }
    let view = inner(area, options.margin);
    let horizontal = axis == Axis.Horizontal;
    let at = (if horizontal { view.x } else { view.y }) as i64;
    let length = min((if horizontal { view.width } else { view.height }) as i64, MAX_COORDINATE - at + 1);
    let gaps = count - 1;
    let gap = if gaps == 0 { 0 } else { clamp(options.spacing as i64, -length, length / gaps) };
    // An overlap increases the available track widths. Track starts still
    // advance monotonically when a track is smaller than the overlap.
    let room = length - gap * gaps;
    var sizes: i64[>..] = [];
    var remaining = room;
    var weight = 0;
    for c in constraints {
        let _, _, growth = detail_constraint(c, length);
        weight += growth;
        sizes.push(0);
    }
    var legacy = -1;
    for priority in 5 {
        for index in count {
            let requested, group, _ = detail_constraint(constraints[index], length);
            if group == priority {
                let size = min(remaining, min(requested, length));
                sizes[index] = size;
                remaining -= size;
                if group != 1 { legacy = index; }
            }
        }
    }
    if weight > 0 {
        var carry = 0;
        for index in count {
            let _, _, growth = detail_constraint(constraints[index], length);
            let share = (remaining % weight) * growth + carry;
            sizes[index] += (remaining / weight) * growth + share / weight;
            carry = share % weight;
        }
    } else if options.justify == Justify.Legacy && legacy >= 0 {
        sizes[legacy] += remaining;
    }
    var used = 0;
    for index in count {
        let size = min(sizes[index], length);
        used = max(used, min(used + size + (if index < gaps { gap } else { 0 }), length));
    }
    let slack = if gap < 0 { 0 } else { length - used };
    var position = 0;
    for index in count {
        let start = min(length, position + detail_justify(options.justify, slack, index, count));
        let size = min(sizes[index], length - start);
        out.push(detail_axis_rect(view, axis, at + start, size));
        position = min(length, position + max(0, sizes[index] + gap));
    }
}

fn layout_spacers(area: Rect, axis: Axis, parts: const Rect[:], out: Rect[>..]&) {
    out.clear();
    let horizontal = axis == Axis.Horizontal;
    let end = if horizontal { detail_right(area) } else { detail_bottom(area) };
    var start = (if horizontal { area.x } else { area.y }) as i64;
    for part in parts {
        let edge = (if horizontal { part.x } else { part.y }) as i64;
        out.push(detail_axis_rect(area, axis, start, clamp(edge - start, 0, MAX_COORDINATE)));
        start = max(start, if horizontal { detail_right(part) } else { detail_bottom(part) });
    }
    out.push(detail_axis_rect(area, axis, start, clamp(end - start, 0, MAX_COORDINATE)));
}
