namespace loon;

import os;
import std;
import .indicators;
import .list;
import src.core.frame;
import src.core.layout;
import src.core.style;
import src.core.text;
import src.terminal.events;

fn detail_fold_ascii(code: i64) -> i64 { return if code >= 'A' && code <= 'Z' { code + 'a' - 'A' } else { code }; }

fn fuzzy_score(query: const u8[:], value: const u8[:]) -> i64 {
    var needle = 0;
    var at = 0;
    var gap = 0;
    var score = 0;
    while needle < query.len && at < value.len {
        let wanted = detail_decode(query, needle);
        let candidate = detail_decode(value, at);
        if detail_fold_ascii(wanted.value) == detail_fold_ascii(candidate.value) {
            score += max(1, 16 - gap);
            needle = wanted.end;
            gap = 0;
        } else { gap += 1; }
        at = candidate.end;
    }
    return if needle == query.len { score } else { -1 };
}

struct FuzzyMatch { index: i64, score: i64 }

fn fuzzy_filter(query: const u8[:], items: const u8[:][:], out: FuzzyMatch[>..]&) {
    out.clear();
    for i in items.len {
        let score = fuzzy_score(query, items[i]);
        if score >= 0 { out.push(FuzzyMatch { i, score }); }
    }
    if query.len > 0 {
        sort(out) { a, b => a.score > b.score || (a.score == b.score && a.index < b.index) };
    }
}

struct ScrollView { x: i32 = 0, y: i32 = 0 }

fn view_scroll(state: ScrollView&, area: Rect, content: Rect, dx: i64, dy: i64) {
    let horizontal = clamp((content.width as i64) - max(area.width, 0), 0, MAX_COORDINATE);
    let vertical = clamp((content.height as i64) - max(area.height, 0), 0, MAX_COORDINATE);
    let x = clamp(state.x as i64, 0, horizontal);
    let y = clamp(state.y as i64, 0, vertical);
    state.x = (x + clamp(dx, -x, horizontal - x)) as i32;
    state.y = (y + clamp(dy, -y, vertical - y)) as i32;
}

fn scroll_view(frame: Frame&, requested: Rect, content: const Frame&, state: ScrollView&, bars: bool = false) {
    let area = intersect(frame.area, requested);
    if area.width <= 0 || area.height <= 0 { return; }
    let vertical = bars && area.width > 1 && content.area.height > area.height;
    let horizontal = bars && area.height > 1 && content.area.width > area.width - (if vertical { 1 } else { 0 });
    let reserve_right = vertical || (horizontal && area.width > 1 && content.area.height > area.height - 1);
    let view = inner(area, Insets { right: if reserve_right { 1 } else { 0 }, bottom: if horizontal { 1 } else { 0 }, .. });
    view_scroll(state, view, content.area, 0, 0);
    clear(frame, area);
    blit(frame, content, Rect { state.x, state.y, view.width, view.height }, Point { view.x, view.y });
    if reserve_right {
        let rail = Rect { area.x, area.y, area.width, view.height };
        scrollbar(frame, rail, ScrollbarState { content.area.height as u32, state.y as u32, view.height as u32 });
    }
    if horizontal {
        let rail = Rect { area.x, area.y, view.width, area.height };
        scrollbar(frame, rail, ScrollbarState { content.area.width as u32, state.x as u32, view.width as u32 },
                  Scrollbar { side: ScrollbarSide.Bottom, .. });
    }
}

struct TreeNode { depth: i32, label: const u8[:], expanded: bool = true }

fn tree_visible(nodes: const TreeNode[:], out: i64[>..]&) {
    out.clear();
    var hidden = -1;
    for i in nodes.len {
        let depth = max(0, nodes[i].depth);
        if hidden >= 0 && depth > hidden { continue; }
        out.push(i);
        hidden = if nodes[i].expanded { -1 } else { depth };
    }
}

fn detail_tree_branch(nodes: const TreeNode[:], index: i64) -> bool {
    return index + 1 < nodes.len && nodes[index + 1].depth > max(0, nodes[index].depth);
}

fn tree_handle(nodes: TreeNode[:], state: ListState&, key: loon_terminal::Key) -> bool {
    if key.action == loon_terminal::KeyAction.Release { return false; }
    var visible: i64[>..] = [];
    tree_visible(nodes, visible);
    if visible.len == 0 { return false; }
    if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down {
        list_move(state, visible.len, if key.code == loon_terminal::KeyCode.Up { -1 } else { 1 });
        return true;
    }
    if state.selected < 0 || state.selected >= visible.len { return false; }
    let index = visible[state.selected];
    if key.code == loon_terminal::KeyCode.Right && detail_tree_branch(nodes, index) {
        if nodes[index].expanded { state.selected += 1; }
        else { nodes[index].expanded = true; }
        return true;
    }
    if key.code == loon_terminal::KeyCode.Left {
        if detail_tree_branch(nodes, index) && nodes[index].expanded { nodes[index].expanded = false; }
        else {
            var parent = state.selected - 1;
            while parent >= 0 && nodes[visible[parent]].depth >= nodes[index].depth { parent -= 1; }
            if parent >= 0 { state.selected = parent; }
        }
        return true;
    }
    return false;
}

fn tree(frame: Frame&, requested: Rect, nodes: const TreeNode[:], state: ListState&,
        style: Style = Style { .. }, selection: Style = Style { reverse: true, .. }) {
    let area = intersect(frame.area, requested);
    if area.height <= 0 || area.width <= 0 { return; }
    var visible: i64[>..] = [];
    tree_visible(nodes, visible);
    if visible.len == 0 { fill(frame, area, style); return; }
    state.selected = clamp(state.selected, -1, visible.len - 1);
    state.offset = clamp(state.offset, 0, max(0, visible.len - area.height));
    if state.selected >= 0 && state.selected < state.offset { state.offset = state.selected; }
    if state.selected >= state.offset + area.height { state.offset = state.selected - area.height + 1; }
    fill(frame, area, style);
    for row in min(area.height as i64, visible.len - state.offset) {
        let index = visible[row + state.offset];
        let y = area.y + row as i32;
        let start = area.x + min(area.width, 2 * clamp(nodes[index].depth, 0, area.width));
        let line = Rect { area.x, y, area.width, 1 };
        let paint = if state.selected == row + state.offset { selection } else { style };
        fill(frame, line, paint);
        if detail_tree_branch(nodes, index) { text(frame, line, start, y, if nodes[index].expanded { "▾" } else { "▸" }, paint); }
        text(frame, line, start + 2, y, nodes[index].label, paint);
    }
}

struct FileEntry { start: i64, end: i64, directory: bool }

root struct FilePicker {
    path:    u8[>..]        = [],
    names:   u8[>..]        = [],
    entries: FileEntry[>..] = [],
    state:   ListState      = ListState { selected: 0, .. },
}

enum PickerResult { None, OpenedDirectory, SelectedFile, Error }

fn picker_open(picker: FilePicker&, directory: const u8[:], suffix: const u8[:] = "") -> bool {
    var path: u8[>..] = [];
    path.append(directory);
    var names: u8[>..] = [];
    if directory.len == 0 || directory.len > 4096 || !list_dir(directory, names) { return false; }
    picker.path.clear();
    picker.path.append(path);
    picker.names.clear();
    picker.names.append(names);
    picker.entries.clear();
    let parent = picker.names.len;
    picker.names.append("..");
    picker.entries.push(FileEntry { parent, parent + 2, true });
    var start = 0;
    for end in names.len {
        if names[end] != '\n' { continue; }
        let name = names[start..end];
        if name != "" {
            let file = str(path, "/", name);
            let dir = is_dir(file);
            let matches = name.len >= suffix.len && name[name.len - suffix.len..] == suffix;
            if dir || (matches && file_exists(file)) { picker.entries.push(FileEntry { start, end, dir }); }
        }
        start = end + 1;
    }
    picker.state = ListState { selected: 0, .. };
    return true;
}

fn picker_handle(picker: FilePicker&, key: loon_terminal::Key, selected: u8[>..]&, suffix: const u8[:] = "") -> PickerResult {
    selected.clear();
    if key.action == loon_terminal::KeyAction.Release { return PickerResult.None; }
    if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down {
        list_move(picker.state, picker.entries.len, if key.code == loon_terminal::KeyCode.Up { -1 } else { 1 });
        return PickerResult.None;
    }
    if key.code != loon_terminal::KeyCode.Enter || picker.state.selected < 0 || picker.state.selected >= picker.entries.len {
        return PickerResult.None;
    }
    let entry = picker.entries[picker.state.selected];
    let is_up = entry.directory && picker.names[entry.start..entry.end] == "..";
    if is_up {
        var slash = picker.path.len - 1;
        while slash > 0 && picker.path[slash] == '/' { slash -= 1; }
        while slash > 0 && picker.path[slash] != '/' { slash -= 1; }
        let parent_dir: u8[>..] = if slash > 0 {
            picker.path[..slash]
        } else if picker.path.len > 0 && picker.path[0] == '/' {
            "/"
        } else {
            str(picker.path, "/..")
        };
        return if picker_open(picker, parent_dir[..], suffix) { PickerResult.OpenedDirectory } else { PickerResult.Error };
    }
    let path = str(picker.path, "/", picker.names[entry.start..entry.end]);
    if entry.directory { return if picker_open(picker, path, suffix) { PickerResult.OpenedDirectory } else { PickerResult.Error }; }
    if !file_exists(path) { return PickerResult.Error; }
    selected.append(path);
    return PickerResult.SelectedFile;
}

fn file_picker(frame: Frame&, area: Rect, picker: FilePicker&, style: Style = Style { .. }) {
    var labels: (const u8[:])[>..] = [];
    for entry in picker.entries { labels.push(picker.names[entry.start..entry.end]); }
    list(frame, area, labels, picker.state, style);
}
