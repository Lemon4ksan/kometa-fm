namespace loon;

import std;
import src.core.frame;
import src.core.layout;
import src.core.paragraph;
import src.core.style;
import src.core.text;

enum MarkerSpacing { Never, WhenSelected, Always }

struct TableCell {
    text:  const u8[:]   = "",
    lines: const Line[:] = EMPTY_LINES[..],
    style: StylePatch    = StylePatch { .. },
    align: Align         = Align.Left,
}

const EMPTY_TABLE_CELLS: TableCell[0]  = [];
const EMPTY_CONSTRAINTS: Constraint[0] = [];

struct TableRow {
    cells:         const TableCell[:] = EMPTY_TABLE_CELLS[..],
    height:        u16                = 1,
    top_margin:    u16                = 0,
    bottom_margin: u16                = 0,
    style:         StylePatch         = StylePatch { .. },
}

struct TableState {
    row:    i64 = -1,
    column: i64 = -1,
    offset: i64 = 0,
}

struct Table {
    style:            Style               = Style { .. },
    header:           TableRow            = TableRow { height: 0, .. },
    footer:           TableRow            = TableRow { height: 0, .. },
    columns:          const Constraint[:] = EMPTY_CONSTRAINTS[..],
    column_spacing:   i32                 = 1,
    marker:           const u8[:]         = "",
    marker_spacing:   MarkerSpacing       = MarkerSpacing.WhenSelected,
    row_highlight:    StylePatch          = StylePatch { reverse: Toggle.On, .. },
    column_highlight: StylePatch          = StylePatch { .. },
    cell_highlight:   StylePatch          = StylePatch { underline: Toggle.On, .. },
}

fn detail_table_height(row: TableRow) -> i64 { (row.height as i64) + row.top_margin + row.bottom_margin }

fn detail_table_row(frame: Frame&, area: Rect, row: TableRow, columns: const Rect[:], table: Table,
                    selected_row: bool, selected_column: i64) {
    let body = inner(area, Insets { top: row.top_margin, bottom: row.bottom_margin, .. });
    let style = patch_style(table.style, row.style);
    let line_style = if selected_row { patch_style(style, table.row_highlight) } else { style };
    fill(frame, body, line_style);
    for index in columns.len {
        let column = columns[index];
        let box = Rect { column.x, body.y, column.width, body.height };
        var cell = TableCell { "", .. };
        if index < row.cells.len { cell = row.cells[index]; }
        var rendered = patch_style(style, cell.style);
        if selected_row { rendered = patch_style(rendered, table.row_highlight); }
        if index == selected_column {
            rendered = patch_style(rendered, table.column_highlight);
            if selected_row { rendered = patch_style(rendered, table.cell_highlight); }
        }
        let layout = Paragraph { style: rendered, align: cell.align, .. };
        if cell.lines.len > 0 { paragraph(frame, box, cell.lines, layout); }
        else { paragraph(frame, box, cell.text, layout); }
    }
    if selected_row && columns.len > 0 {
        let marker = Rect { body.x, body.y, (columns[0].x - body.x), body.height };
        text(frame, marker, marker.x, marker.y, table.marker, line_style);
    }
}

fn table(frame: Frame&, area: Rect, rows: const TableRow[:], state: TableState&,
         options: Table = Table { .. }) {
    fill(frame, area, options.style);
    let height = max(area.height, 0) as i64;
    let header = min(height, detail_table_height(options.header));
    let footer = min(height - header, detail_table_height(options.footer));
    let room = height - header - footer;
    state.row = clamp(state.row, -1, rows.len - 1);
    state.offset = clamp(state.offset, 0, max(0, rows.len - 1));
    var constraints: Constraint[>..] = [];
    if options.columns.len > 0 { constraints.append(options.columns); }
    else {
        var count = max(options.header.cells.len, options.footer.cells.len);
        for row in rows { count = max(count, row.cells.len); }
        for index in count { constraints.push(Constraint.Fill { 1 }); }
    }
    state.column = clamp(state.column, -1, constraints.len - 1);
    let show_marker = options.marker_spacing == MarkerSpacing.Always
                        || (options.marker_spacing == MarkerSpacing.WhenSelected && state.row >= 0);
    let marker_width = if show_marker { min(text_width(options.marker), max(0, area.width)) } else { 0 };
    let body = inner(area, Insets { left: marker_width as i32, .. });
    var columns: Rect[>..] = [];
    arrange(body, Axis.Horizontal, constraints, columns, Layout { spacing: options.column_spacing, .. });
    if header > 0 {
        detail_table_row(frame, Rect { area.x, area.y, area.width, header as i32 },
                         options.header, columns, options, false, -1);
    }
    if footer > 0 {
        let y = min(MAX_COORDINATE, area.y + height - footer) as i32;
        detail_table_row(frame, Rect { area.x, y, area.width, footer as i32 },
                         options.footer, columns, options, false, -1);
    }
    if state.row >= 0 && room > 0 {
        state.offset = min(state.offset, state.row);
        var used = 0;
        for index in state.offset..state.row + 1 { used += detail_table_height(rows[index]); }
        while state.offset < state.row && used > room {
            used -= detail_table_height(rows[state.offset]);
            state.offset += 1;
        }
    }
    var consumed = 0;
    for index in state.offset..rows.len {
        if consumed >= room { break; }
        let size = min(room - consumed, detail_table_height(rows[index]));
        let y = min(MAX_COORDINATE, area.y + header + consumed) as i32;
        detail_table_row(frame, Rect { area.x, y, area.width, size as i32 }, rows[index],
                         columns, options, state.row == index, state.column);
        consumed += size;
    }
}

struct Tabs {
    style:     Style       = Style { .. },
    highlight: StylePatch  = StylePatch { reverse: Toggle.On, .. },
    divider:   const u8[:] = "│",
    left:      const u8[:] = " ",
    right:     const u8[:] = " ",
}

fn tabs(frame: Frame&, area: Rect, labels: const u8[:][:], selected: i64,
        options: Tabs = Tabs { .. }) {
    fill(frame, area, options.style);
    let end = detail_right(intersect(frame.area, area));
    var x = area.x as i64;
    for index in labels.len {
        if x >= end { break; }
        let style = if index == selected { patch_style(options.style, options.highlight) } else { options.style };
        for part in [options.left, labels[index], options.right] {
            if x < end { text(frame, area, x as i32, area.y, part, style); }
            x += text_width(part);
        }
        if index + 1 < labels.len && x < end {
            text(frame, area, x as i32, area.y, options.divider, options.style);
            x += text_width(options.divider);
        }
    }
}

fn tabs(frame: Frame&, area: Rect, labels: const Line[:], selected: i64,
        options: Tabs = Tabs { .. }) {
    fill(frame, area, options.style);
    let clip = intersect(frame.area, area);
    if clip.width == 0 || !contains(clip, clip.x, area.y) { return; }
    let end = detail_right(clip);
    let left = text_width(options.left);
    let right = text_width(options.right);
    let divider = text_width(options.divider);
    var x = area.x as i64;
    for index in labels.len {
        if x >= end { break; }
        let style = if index == selected { patch_style(options.style, options.highlight) } else { options.style };
        text(frame, clip, x as i32, area.y, options.left, style);
        x += left;
        var runs: TextRun[>..] = [];
        let width = detail_runs(labels[index], runs);
        detail_paint_runs(frame, clip, labels[index], runs, x, area.y, style);
        x += width;
        if x < end { text(frame, clip, x as i32, area.y, options.right, style); }
        x += right;
        if index + 1 < labels.len && x < end {
            text(frame, clip, x as i32, area.y, options.divider, options.style);
            x += divider;
        }
    }
}
