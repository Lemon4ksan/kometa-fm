namespace loon;

import std;
import .frame;
import .layout;
import .paragraph;

struct HistoryRow { index: i64, width: i32 }

root struct Scrollback {
    rows:   HistoryRow[>..] = [],
    cells:  Cell[>..]       = [],
    glyphs: u8[>..]         = [],
}

fn clear_scrollback(history: Scrollback&) {
    history.rows.clear();
    history.cells.clear();
    history.glyphs.clear();
}

fn detail_record_rows(history: Scrollback&, frame: const Frame&, count: i32) {
    for y in count {
        history.rows.push(HistoryRow { history.cells.len, frame.area.width });
        for x in frame.area.width {
            var cell = frame.cells[detail_index(frame.area, x, y)];
            if cell.length != 0 {
                let offset = history.glyphs.len;
                history.glyphs.append(frame.glyphs[cell.offset..cell.offset + cell.length]);
                cell.offset = offset;
            }
            history.cells.push(cell);
        }
    }
}

fn history_cell(history: const Scrollback&, x: i32, y: i64) -> Cell, bool {
    if y < 0 || y >= history.rows.len || x < 0 || x >= history.rows[y].width { return Cell { .. }, false; }
    return history.cells[history.rows[y].index + x], true;
}

fn snapshot_scrollback(history: const Scrollback&, out: u8[>..]&) {
    out.clear();
    for row in history.rows {
        for x in row.width {
            let cell = history.cells[row.index + x];
            if cell.width == 0 { continue; }
            if cell.length == 0 { out.push(' '); }
            else { out.append(history.glyphs[cell.offset..cell.offset + cell.length]); }
        }
        out.push('\n');
    }
}

fn scroll_up(frame: Frame&, count: i32, history: Scrollback&) {
    let lines = clamp(count, 0, frame.area.height);
    if lines == 0 { return; }
    detail_record_rows(history, frame, lines);
    scroll_region(frame, 0, frame.area.height, lines);
}

fn scroll_region(frame: Frame&, start: i32, end: i32, rows: i32) -> bool {
    if start < 0 || end <= start || end > frame.area.height { return false; }
    if rows == 0 { return true; }
    let height = end - start;
    let amount = clamp(rows as i64, -(height as i64), height) as i32;
    let source = if amount > 0 { start + amount } else { start };
    let dest = if amount < 0 { start - amount } else { start };
    let kept = height - abs(amount);
    var next = Frame { .. };
    assert(begin(next, frame.area.width, frame.area.height));
    blit(next, frame, Rect { 0, 0, frame.area.width, start }, Point { 0, 0 });
    blit(next, frame, Rect { 0, source, frame.area.width, kept }, Point { 0, dest });
    blit(next, frame, Rect { 0, end, frame.area.width, frame.area.height - end }, Point { 0, end });
    next.cursor = frame.cursor;
    detail_copy_frame(frame, next);
    return true;
}

fn snapshot(frame: const Frame&, area: Rect, out: u8[>..]&) {
    let clip = intersect(frame.area, area);
    if clip == frame.area { snapshot(frame, out); return; }
    var region = Frame { .. };
    assert(begin(region, clip.width, clip.height));
    blit(region, frame, clip, Point { 0, 0 });
    snapshot(region, out);
}

fn join_frames(out: Frame&, first: const Frame&, second: const Frame&, axis: Axis,
               gap: i32 = 0, alignment: Align = Align.Left) -> bool {
    let horizontal = axis == Axis.Horizontal;
    let padding = max(0, gap);
    let width = if horizontal { (first.area.width as i64) + padding + second.area.width }
                else { max(first.area.width, second.area.width) };
    let height = if horizontal { max(first.area.height, second.area.height) }
                 else { (first.area.height as i64) + padding + second.area.height };
    if width > MAX_FRAME_DIMENSION || height > MAX_FRAME_DIMENSION { return false; }
    var joined = Frame { .. };
    if !begin(joined, width as i32, height as i32) { return false; }
    let first_at = if horizontal { Point { 0, detail_aligned(alignment, height, first.area.height) as i32 } }
                   else { Point { detail_aligned(alignment, width, first.area.width) as i32, 0 } };
    let second_at = if horizontal {
        Point { first.area.width + padding, detail_aligned(alignment, height, second.area.height) as i32 }
    } else { Point { detail_aligned(alignment, width, second.area.width) as i32, first.area.height + padding } };
    blit(joined, first, first.area, first_at);
    blit(joined, second, second.area, second_at);
    detail_copy_frame(out, joined);
    return true;
}
