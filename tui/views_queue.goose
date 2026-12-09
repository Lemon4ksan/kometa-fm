// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// View 3 (`Queue & Sources`): Full scrollable Queue, Playlists, Now Playing card with
// cover art, pure-Goose PC File Browser, URL bar, draggable splitters, and DSP Tools modal.
namespace kometa_tui;

import std;
import os;
import loon from "../vendor/loon";
import kometa from "..";
import kometa_ipc from "../ipc";

// Kept in `views_queue.goose` so `tui/client.goose`'s `thread_fn tui_ws_worker` stays isolated.
var g_full_queue: TuiFullQueueCache = TuiFullQueueCache { .. };

struct TuiBrowserEntry {
    start:  i64  = 0,
    end:    i64  = 0,
    is_dir: bool = false,
    is_up:  bool = false,
    is_drv: bool = false,
}

root struct TuiFileBrowser {
    ready:      bool                 = false,
    in_drives:  bool                 = false,
    filter_all: bool                 = false,
    dir:        u8[>..]              = [],
    names:      u8[>..]              = [],
    entries:    TuiBrowserEntry[>..] = [],
    selected:   i64                  = 0,
    offset:     i64                  = 0,
}

var g_browser: TuiFileBrowser = TuiFileBrowser { .. };

fn tui_browser_reset() {
    g_browser.ready = false;
    g_browser.in_drives = false;
    g_browser.filter_all = false;
    g_browser.dir.clear();
    g_browser.names.clear();
    g_browser.entries.clear();
    g_browser.selected = 0;
    g_browser.offset = 0;
}

fn tui_queue_reset() {
    g_full_queue = TuiFullQueueCache { .. };
}

fn tui_queue_sync_text(pkt: const kometa_ipc::DaemonQueueText&) -> bool {
    return model_sync_queue_text(g_full_queue, pkt);
}

fn tui_queue_len(m: const TuiModel&) -> i64 {
    if g_full_queue.count > 0 { return clamp(g_full_queue.count, 0, 128); }
    return clamp(m.snap.queue_window_len, 0, kometa_ipc::SNAPSHOT_QUEUE_CAP);
}

fn tui_queue_total_count(m: const TuiModel&) -> i64 {
    if g_full_queue.count > 0 {
        return max(g_full_queue.total, max(g_full_queue.count, m.snap.queue_count));
    }
    return m.snap.queue_count;
}

fn tui_queue_start_idx(m: const TuiModel&) -> i64 {
    if g_full_queue.count > 0 { return 0; }
    return m.snap.queue_window_start;
}

fn tui_queue_cur_idx(m: const TuiModel&) -> i64 {
    if g_full_queue.count > 0 && g_full_queue.cursor >= 0 { return g_full_queue.cursor; }
    return m.snap.queue_idx;
}

fn tui_queue_entry_at(m: const TuiModel&, r: i64) -> TuiQueueEntry {
    if g_full_queue.count > 0 {
        let idx = clamp(r, 0, clamp(g_full_queue.count, 1, 128) - 1);
        return g_full_queue.items[idx];
    }
    let idx = clamp(r, 0, max(0, clamp(m.snap.queue_window_len, 1, kometa_ipc::SNAPSHOT_QUEUE_CAP) - 1));
    let qv .= m.snap.queue_items[idx];
    var out = TuiQueueEntry { duration_ms: qv.duration_ms, is_stream: qv.is_stream, .. };
    kometa_ipc::ipc_set_text8(out.title, out.title_len, kometa_ipc::ipc_text(qv.title, qv.title_len));
    kometa_ipc::ipc_set_text16(out.uri, out.uri_len, kometa_ipc::ipc_text(qv.uri, qv.uri_len));
    return out;
}

fn tui_queue_local_move(m: TuiModel&, src_abs: i64, dst_abs: i64) {
    guard src_abs != dst_abs else { return; }
    if g_full_queue.count > 0 {
        let n = clamp(g_full_queue.count, 0, 128);
        guard src_abs >= 0 && src_abs < n && dst_abs >= 0 && dst_abs < n else { return; }
        let saved = g_full_queue.items[src_abs];
        if src_abs < dst_abs {
            for i in src_abs..dst_abs { g_full_queue.items[i] = g_full_queue.items[i + 1]; }
        } else {
            var i = src_abs;
            while i > dst_abs {
                g_full_queue.items[i] = g_full_queue.items[i - 1];
                i -= 1;
            }
        }
        g_full_queue.items[dst_abs] = saved;
        if g_full_queue.cursor == src_abs {
            g_full_queue.cursor = dst_abs;
        } else if src_abs < g_full_queue.cursor && g_full_queue.cursor <= dst_abs {
            g_full_queue.cursor -= 1;
        } else if dst_abs <= g_full_queue.cursor && g_full_queue.cursor < src_abs {
            g_full_queue.cursor += 1;
        }
        if m.snap.queue_idx == g_full_queue.cursor && g_full_queue.cursor >= 0 {
            m.snap.queue_idx = g_full_queue.cursor;
        }
        return;
    }
    guard m.offline_mode && m.snap.queue_window_len > 0 else { return; }
    let s0 = src_abs - m.snap.queue_window_start;
    let d0 = dst_abs - m.snap.queue_window_start;
    let wn = clamp(m.snap.queue_window_len, 0, kometa_ipc::SNAPSHOT_QUEUE_CAP);
    guard s0 >= 0 && s0 < wn && d0 >= 0 && d0 < wn else { return; }
    let saved = m.snap.queue_items[s0];
    if s0 < d0 {
        for i in s0..d0 { m.snap.queue_items[i] = m.snap.queue_items[i + 1]; }
    } else {
        var i = s0;
        while i > d0 {
            m.snap.queue_items[i] = m.snap.queue_items[i - 1];
            i -= 1;
        }
    }
    m.snap.queue_items[d0] = saved;
}

fn tui_queue_local_remove(m: TuiModel&, abs_idx: i64) {
    if g_full_queue.count > 0 && m.offline_mode {
        let n = clamp(g_full_queue.count, 0, 128);
        guard abs_idx >= 0 && abs_idx < n else { return; }
        for i in abs_idx..(n - 1) { g_full_queue.items[i] = g_full_queue.items[i + 1]; }
        g_full_queue.count = n - 1;
        if g_full_queue.total > 0 { g_full_queue.total -= 1; }
        if g_full_queue.cursor == abs_idx {
            g_full_queue.cursor = if g_full_queue.count > 0 { min(abs_idx, g_full_queue.count - 1) } else { -1 };
        } else if g_full_queue.cursor > abs_idx {
            g_full_queue.cursor -= 1;
        }
        m.snap.queue_count = g_full_queue.count;
        m.q_table.row = clamp(m.q_table.row, 0, max(0, g_full_queue.count - 1));
        return;
    }
    guard m.offline_mode && m.snap.queue_window_len > 0 else { return; }
    let idx = abs_idx - m.snap.queue_window_start;
    let wn = clamp(m.snap.queue_window_len, 0, kometa_ipc::SNAPSHOT_QUEUE_CAP);
    guard idx >= 0 && idx < wn else { return; }
    for i in idx..(wn - 1) { m.snap.queue_items[i] = m.snap.queue_items[i + 1]; }
    m.snap.queue_window_len = wn - 1;
    if m.snap.queue_count > 0 { m.snap.queue_count -= 1; }
    m.q_table.row = clamp(m.q_table.row, 0, max(0, m.snap.queue_window_len - 1));
}

fn tui_queue_local_clear(m: TuiModel&) {
    guard m.offline_mode else { return; }
    g_full_queue = TuiFullQueueCache { .. };
    m.snap.queue_count = 0;
    m.snap.queue_window_len = 0;
    m.snap.queue_idx = -1;
}

fn tui_browser_is_alpha(b: u8) -> bool {
    return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z');
}

fn tui_browser_is_win_drive_root(p: const u8[:]) -> bool {
    if p.len == 2 { return tui_browser_is_alpha(p[0]) && p[1] == ':'; }
    if p.len == 3 { return tui_browser_is_alpha(p[0]) && p[1] == ':' && (p[2] == '/' || p[2] == '\\'); }
    return false;
}

fn tui_browser_ends_ci(s: const u8[:], suf: const u8[:]) -> bool {
    guard s.len >= suf.len else { return false; }
    let off = s.len - suf.len;
    for i in suf.len {
        if tui_ascii_lower(s[off + i]) != tui_ascii_lower(suf[i]) { return false; }
    }
    return true;
}

fn tui_browser_is_media_file(name: const u8[:]) -> bool {
    let exts: const u8[:][9] = [".mp3", ".flac", ".wav", ".ogg", ".opus", ".m4a", ".aac", ".m3u", ".m3u8"];
    for ext in exts {
        if tui_browser_ends_ci(name, ext) { return true; }
    }
    return false;
}

fn tui_browser_normalize_dir(raw: const u8[:], out: u8[>..]&) {
    out.clear();
    if raw.len == 0 || raw == "." {
        if kometa_ipc::proc_cwd(out) && out.len > 0 { return; }
        out.append(".");
        return;
    }
    for b in raw {
        out.push(if b == '\\' { '/' } else { b });
    }
    if out.len == 2 && tui_browser_is_alpha(out[0]) && out[1] == ':' {
        out.push('/');
        return;
    }
    while out.len > 1 && out[out.len - 1] == '/' {
        if out.len == 3 && tui_browser_is_alpha(out[0]) && out[1] == ':' { break; }
        out.resize(out.len - 1);
    }
}

fn tui_browser_parent_dir(cur: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var src_buf: u8[>..] = [];
    src_buf.append(cur);
    var last_sep: i64 = -1;
    for i in src_buf.len {
        if src_buf[i] == '/' || src_buf[i] == '\\' { last_sep = i; }
    }
    if last_sep < 0 && !tui_browser_is_win_drive_root(src_buf[..]) {
        var cwd: u8[>..] = [];
        guard kometa_ipc::proc_cwd(cwd) && cwd.len > 0 && cwd[..] != cur else { return false; }
        src_buf.clear();
        src_buf.append(cwd[..]);
        last_sep = -1;
        for i in src_buf.len {
            if src_buf[i] == '/' || src_buf[i] == '\\' { last_sep = i; }
        }
    }
    let sl = src_buf[..];
    if tui_browser_is_win_drive_root(sl) { return false; }
    if sl == "/" {
        out.append("/");
        return true;
    }
    guard last_sep >= 0 else { return false; }
    if last_sep == 0 {
        out.append("/");
        return true;
    }
    if last_sep == 2 && tui_browser_is_alpha(sl[0]) && sl[1] == ':' {
        out.append(sl[..2]);
        out.push('/');
        return true;
    }
    out.append(sl[..last_sep]);
    return true;
}

fn tui_browser_entry_gt(names: const u8[:], a: TuiBrowserEntry, b: TuiBrowserEntry) -> bool {
    if a.is_dir != b.is_dir { return !a.is_dir && b.is_dir; }
    let sa = names[a.start..a.end];
    let sb = names[b.start..b.end];
    let n = min(sa.len, sb.len);
    for i in n {
        let ca = tui_ascii_lower(sa[i]);
        let cb = tui_ascii_lower(sb[i]);
        if ca != cb { return ca > cb; }
    }
    for i in n {
        if sa[i] != sb[i] { return sa[i] > sb[i]; }
    }
    return sa.len > sb.len;
}

fn tui_browser_join(dir: const u8[:], name: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append(dir);
    if out.len > 0 && out[out.len - 1] != '/' && out[out.len - 1] != '\\' {
        out.push('/');
    }
    out.append(name);
}

fn tui_browser_open_drives(m: TuiModel&) {
    g_browser.ready = true;
    g_browser.in_drives = true;
    g_browser.filter_all = m.browser_filter_all;
    g_browser.dir.clear();
    g_browser.dir.append("Drives");
    g_browser.names.clear();
    g_browser.entries.clear();

    var drv: u8[3] = ['A', ':', '/'];
    for d in 'A'..('Z' + 1) {
        drv[0] = d as u8;
        if is_dir(drv[..]) {
            let s = g_browser.names.len;
            g_browser.names.append(drv[..]);
            g_browser.entries.push(TuiBrowserEntry { start: s, end: g_browser.names.len, is_dir: true, is_drv: true, .. });
        }
    }
    if g_browser.entries.len == 0 && is_dir("/") {
        let s = g_browser.names.len;
        g_browser.names.push('/');
        g_browser.entries.push(TuiBrowserEntry { start: s, end: g_browser.names.len, is_dir: true, is_drv: true, .. });
    }
    g_browser.selected = 0;
    g_browser.offset = 0;
    m.browser_scroll = 0;
    m.browser_marquee_gen = m.ui_tick;
    kometa_ipc::ipc_set_text16(m.browser_dir, m.browser_dir_len, "Drives");
    m.vis_layout.dirty_save = true;
}

fn tui_browser_open_dir(m: TuiModel&, dir_path: const u8[:], reset_sel: bool = true) -> bool {
    if dir_path == "Drives" || dir_path == "drives" {
        tui_browser_open_drives(m);
        return true;
    }
    var norm: u8[>..] = [];
    tui_browser_normalize_dir(dir_path, norm);
    guard norm.len > 0 && is_dir(norm[..]) else { return false; }

    var raw_names: u8[>..] = [];
    guard list_dir(norm[..], raw_names) else { return false; }

    g_browser.ready = true;
    g_browser.in_drives = false;
    g_browser.filter_all = m.browser_filter_all;
    g_browser.dir.clear();
    g_browser.dir.append(norm[..]);
    g_browser.names.clear();
    g_browser.names.append(raw_names[..]);
    g_browser.entries.clear();

    var sort_start: i64 = 0;
    if norm[..] != "/" {
        let up_s = g_browser.names.len;
        g_browser.names.append("..");
        g_browser.entries.push(TuiBrowserEntry { start: up_s, end: g_browser.names.len, is_dir: true, is_up: true, .. });
        sort_start = 1;
    }

    var full:  u8[>..] = [];
    var start: i64     = 0;
    for end in (raw_names.len + 1) {
        if end < raw_names.len && raw_names[end] != '\n' { continue; }
        var actual_end = end;
        if actual_end > start && raw_names[actual_end - 1] == '\r' { actual_end -= 1; }
        let nm = raw_names[start..actual_end];
        let prev_start = start;
        start = end + 1;
        guard nm.len > 0 && nm != "." && nm != ".." else { continue; }
        if !m.browser_filter_all && nm[0] == '.' { continue; }
        tui_browser_join(norm[..], nm, full);
        let d = is_dir(full[..]);
        if d || (file_exists(full[..]) && (m.browser_filter_all || tui_browser_is_media_file(nm))) {
            g_browser.entries.push(TuiBrowserEntry { start: prev_start, end: actual_end, is_dir: d, .. });
        }
    }

    for i in (sort_start + 1)..g_browser.entries.len {
        let key = g_browser.entries[i];
        var j = i;
        while j > sort_start && tui_browser_entry_gt(g_browser.names[..], g_browser.entries[j - 1], key) {
            g_browser.entries[j] = g_browser.entries[j - 1];
            j -= 1;
        }
        g_browser.entries[j] = key;
    }

    if reset_sel {
        g_browser.selected = 0;
        g_browser.offset = 0;
        m.browser_scroll = 0;
    } else {
        let max_s = max(0, g_browser.entries.len - 1);
        g_browser.selected = clamp(g_browser.selected, 0, max_s);
        m.browser_scroll = clamp(m.browser_scroll, 0, max_s);
        g_browser.offset = m.browser_scroll;
    }
    m.browser_marquee_gen = m.ui_tick;
    kometa_ipc::ipc_set_text16(m.browser_dir, m.browser_dir_len, norm[..]);
    m.vis_layout.dirty_save = true;
    return true;
}

fn tui_browser_refresh(m: TuiModel&) {
    if g_browser.in_drives {
        tui_browser_open_drives(m);
        return;
    }
    var cur: u8[>..] = [];
    cur.append(g_browser.dir[..]);
    if !tui_browser_open_dir(m, cur[..], false) {
        let _ = tui_browser_open_dir(m, ".", true);
    }
}

fn tui_browser_go_up(m: TuiModel&) {
    guard !g_browser.in_drives else { return; }
    var parent: u8[>..] = [];
    if !tui_browser_parent_dir(g_browser.dir[..], parent) {
        tui_browser_open_drives(m);
        return;
    }
    if !tui_browser_open_dir(m, parent[..], true) {
        tui_browser_open_drives(m);
    }
}

fn tui_browser_home_dir(out: u8[>..]&) -> bool {
    out.clear();
    if env("USERPROFILE", out) && out.len > 0 && is_dir(out[..]) { return true; }
    out.clear();
    if env("HOME", out) && out.len > 0 && is_dir(out[..]) { return true; }
    out.clear();
    if kometa_ipc::proc_cwd(out) && out.len > 0 && is_dir(out[..]) { return true; }
    return false;
}

fn tui_browser_open_home(m: TuiModel&) {
    var home: u8[>..] = [];
    if tui_browser_home_dir(home) && tui_browser_open_dir(m, home[..], true) { return; }
    tui_browser_open_drives(m);
}

fn tui_browser_open_music(m: TuiModel&) {
    var home: u8[>..] = [];
    if tui_browser_home_dir(home) {
        var cand: u8[>..] = [];
        tui_browser_join(home[..], "Music", cand);
        if is_dir(cand[..]) && tui_browser_open_dir(m, cand[..], true) { return; }
        tui_browser_join(home[..], "Музыка", cand);
        if is_dir(cand[..]) && tui_browser_open_dir(m, cand[..], true) { return; }
        if tui_browser_open_dir(m, home[..], true) { return; }
    }
    tui_browser_open_drives(m);
}

fn tui_browser_ensure_ready(m: TuiModel&) {
    if !g_browser.ready {
        let saved = kometa_ipc::ipc_text(m.browser_dir, m.browser_dir_len);
        if saved.len > 0 && tui_browser_open_dir(m, saved, true) { return; }
        var cwd: u8[>..] = [];
        if kometa_ipc::proc_cwd(cwd) && cwd.len > 0 && tui_browser_open_dir(m, cwd[..], true) { return; }
        if tui_browser_open_dir(m, ".", true) { return; }
        tui_browser_open_drives(m);
    } else if g_browser.filter_all != m.browser_filter_all {
        tui_browser_refresh(m);
    }
}

fn tui_browser_list_media_in_dir(dir_path: const u8[:], out_paths: u8[>..]&, out_spans: i64[>..]&) {
    out_paths.clear();
    out_spans.clear();
    var norm: u8[>..] = [];
    tui_browser_normalize_dir(dir_path, norm);
    guard norm.len > 0 && is_dir(norm[..]) else { return; }
    var raw_names: u8[>..] = [];
    guard list_dir(norm[..], raw_names) else { return; }

    var cands: TuiBrowserEntry[>..] = [];
    var full:  u8[>..]              = [];
    var start: i64                  = 0;
    for end in (raw_names.len + 1) {
        if end < raw_names.len && raw_names[end] != '\n' { continue; }
        var actual_end = end;
        if actual_end > start && raw_names[actual_end - 1] == '\r' { actual_end -= 1; }
        let nm = raw_names[start..actual_end];
        let ps = start;
        start = end + 1;
        guard nm.len > 0 && nm[0] != '.' && tui_browser_is_media_file(nm) else { continue; }
        tui_browser_join(norm[..], nm, full);
        if file_exists(full[..]) && !is_dir(full[..]) {
            cands.push(TuiBrowserEntry { start: ps, end: actual_end, .. });
        }
    }
    for i in 1..cands.len {
        let key = cands[i];
        var j = i;
        while j > 0 && tui_browser_entry_gt(raw_names[..], cands[j - 1], key) {
            cands[j] = cands[j - 1];
            j -= 1;
        }
        cands[j] = key;
    }
    let lim = min(cands.len, 128);
    for i in lim {
        let e = cands[i];
        tui_browser_join(norm[..], raw_names[e.start..e.end], full);
        if full.len <= 256 {
            let s = out_paths.len;
            out_paths.append(full[..]);
            out_spans.push(s);
            out_spans.push(out_paths.len);
        }
    }
}

fn tui_repeat_label(r: u8) -> const u8[:] {
    if r == 1 { return "One"; }
    if r == 2 { return "All"; }
    return "Off";
}

fn tui_gen_label(k: i64) -> const u8[:] {
    if k == 1 { return "LogSweep"; }
    if k == 2 { return "WhiteNoise"; }
    if k == 3 { return "PinkNoise"; }
    return "Sine 1kHz";
}

fn tui_draw_queue_list(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let focused = m.q_focus == QueueSubFocus.QueueList && !m.show_dsp_modal;
    let total_count = tui_queue_total_count(m);
    let q_hdr = str(" Queue (", total_count, ") ");
    let box = loon::panel(frame, area, q_hdr[..], if focused { tui_cream_style() } else { tui_border_idle_style() });
    let rep_lbl = str("[Rep:", tui_repeat_label(m.snap.repeat_mode), "]");
    let shuf_lbl = if m.snap.shuffle { "[Shuf:ON]" } else { "[Shuf:Off]" };
    let shuf_x = area.x + area.width - 2 - (shuf_lbl.len as i32);
    let rep_x = shuf_x - 1 - (rep_lbl.len as i32);
    if area.height >= 1 && rep_x >= area.x + 1 + (q_hdr.len as i32) + 1 {
        m.q_rep_rect = loon::Rect { rep_x, area.y, rep_lbl.len as i32, 1 };
        m.q_shuf_rect = loon::Rect { shuf_x, area.y, shuf_lbl.len as i32, 1 };
        loon::text(frame, area, rep_x, area.y, rep_lbl[..], if m.snap.repeat_mode != 0 { tui_accent_style() } else { tui_dim_style() });
        loon::text(frame, area, shuf_x, area.y, shuf_lbl[..], if m.snap.shuffle { tui_accent_style() } else { tui_dim_style() });
    }
    guard box.width >= 10 && box.height >= 1 else { return; }
    m.q_list_rect = box;

    let n = tui_queue_len(m);
    if n == 0 {
        m.q_table.row = 0;
        m.q_table.offset = 0;
        m.q_scroll = 0;
        loon::text(frame, box, box.x, box.y, "Queue empty. Pick a track or enter a URL.", tui_dim_style());
        return;
    }

    let vis_rows = max(1, box.height as i64);
    m.q_table.row = clamp(m.q_table.row, 0, n - 1);
    m.q_scroll = clamp(m.q_scroll, max(0, m.q_table.row - vis_rows + 1), min(m.q_table.row, max(0, n - vis_rows)));
    m.q_table.offset = m.q_scroll;

    let start_idx = tui_queue_start_idx(m);
    let cur_abs = if g_full_queue.count > 0 {
        if m.snap.queue_idx >= 0 { m.snap.queue_idx } else { g_full_queue.cursor }
    } else {
        m.snap.queue_idx
    };
    var dur_s:   u8[>..]   = [];
    var lbl_fit: u8[..512] = [];
    var row_txt: u8[>..]   = [];
    for vr in min(vis_rows, n - m.q_scroll) {
        let r = m.q_scroll + vr;
        let abs_idx = start_idx + r;
        let qv = tui_queue_entry_at(m, r);
        let is_cur = (abs_idx == cur_abs);
        let is_sel = (r == m.q_table.row);
        let lbl_raw = if qv.title_len > 0 {
            kometa_ipc::ipc_text(qv.title, qv.title_len)
        } else if qv.uri_len > 0 {
            tui_strip_dir(kometa_ipc::ipc_text(qv.uri, qv.uri_len))
        } else {
            "(track)"
        };
        tui_fmt_mmss(qv.duration_ms, dur_s);
        let tag: u8[>..] = if qv.is_stream {
            " [LIVE]"
        } else if qv.duration_ms == 0 {
            " [--:--]"
        } else {
            str(" [", dur_s[..], "]")
        };
        let mark = if is_cur && is_sel { ">*" } else if is_cur { " *" } else if is_sel { "> " } else { "  " };
        let prefix = str(mark, abs_idx + 1, ". ");
        let avail_cols = max(1, box.width - prefix.len - tag.len);
        if is_sel || is_cur {
            let gen = if is_sel { m.sel_marquee_gen } else { m.title_marquee_gen };
            tui_marquee_window(lbl_raw, avail_cols, m.ui_tick, gen, lbl_fit);
        } else {
            tui_utf8_truncate_dots(lbl_raw, avail_cols, lbl_fit);
        }
        let used_cols = tui_utf8_display_width(lbl_fit[..]);
        let gap_cols = max(0, box.width - prefix.len - used_cols - tag.len);
        row_txt.clear();
        row_txt.append(prefix[..]);
        row_txt.append(lbl_fit[..]);
        for _ in gap_cols { row_txt.push(' '); }
        row_txt.append(tag[..]);
        let st = if is_sel && focused {
            g_ui_styles.sel_row
        } else if is_sel {
            g_ui_styles.surface_warn
        } else if is_cur {
            tui_ok_style()
        } else {
            tui_deck_style()
        };
        let rect = loon::Rect { box.x, box.y + (vr as i32), box.width, 1 };
        loon::fill(frame, rect, st);
        loon::text(frame, rect, box.x, rect.y, row_txt[..], st);
    }
}

fn tui_draw_playlists_pane(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let focused = (m.q_focus == QueueSubFocus.Playlists || m.pl_creating) && !m.show_dsp_modal;
    let act_pl = kometa_ipc::ipc_text(m.playlists.active, m.playlists.active_len);
    let act_name = if act_pl.len > 0 { act_pl } else { kometa_ipc::ipc_text(m.snap.active_playlist, m.snap.active_playlist_len) };
    var hdr_txt: u8[>..] = [];
    if act_name.len > 0 {
        var short_act: u8[..64] = [];
        tui_utf8_truncate_dots(act_name, max(6, (area.width as i64) - 16), short_act);
        hdr_txt.append(str(" Playlists [", short_act[..], "] "));
    } else {
        hdr_txt.append(" Playlists ");
    }
    let box = loon::panel(frame, area, hdr_txt[..], if focused { tui_cream_style() } else { tui_border_idle_style() });
    m.q_pl_rect = area;
    guard box.width >= 10 && box.height >= 2 else { return; }

    if m.pl_creating {
        let ed_r = loon::Rect { box.x, box.y, box.width, 1 };
        loon::fill(frame, ed_r, tui_surface_style());
        let cur_in = kometa_ipc::ipc_text(m.pl_input, m.pl_input_len);
        let line = str("New playlist: ", cur_in);
        loon::text(frame, ed_r, ed_r.x, ed_r.y, line[..], tui_surface_style());
        let cw = tui_utf8_display_width(line[..]) as i32;
        loon::set_cursor(frame, min(ed_r.x + ed_r.width - 1, ed_r.x + cw), ed_r.y);
    } else {
        let bx = box.x;
        let by = box.y;
        let b_new = "[+New]";
        let b_sav = "[Save]";
        let b_del = "[Del]";
        if box.width >= 19 {
            m.q_pl_new_rect = loon::Rect { bx, by, 6, 1 };
            m.q_pl_save_rect = loon::Rect { bx + 7, by, 6, 1 };
            m.q_pl_del_rect = loon::Rect { bx + 14, by, 5, 1 };
            loon::text(frame, box, bx, by, b_new, g_ui_styles.surface_accent);
            loon::text(frame, box, bx + 7, by, b_sav, g_ui_styles.surface_ok);
            loon::text(frame, box, bx + 14, by, b_del, g_ui_styles.surface_warn);
            if box.width >= 30 {
                loon::text(frame, box, bx + 20, by, "n/s/x", tui_dim_style());
            }
        }
    }

    let list_r = loon::Rect { box.x, box.y + 1, box.width, max(0, box.height - 1) };
    m.q_pl_list_rect = list_r;
    guard list_r.height >= 1 else { return; }

    let pl_n = clamp(m.playlists.count, 0, kometa_ipc::PLAYLIST_LIST_CAP);
    if pl_n == 0 {
        m.pl_sel = 0;
        loon::text(frame, list_r, list_r.x, list_r.y, "No playlists yet (+New / n)", tui_dim_style());
        return;
    }

    m.pl_sel = clamp(m.pl_sel, 0, pl_n - 1);
    let vis_rows = max(1, list_r.height as i64);
    let off = clamp(m.pl_sel - vis_rows / 2, 0, max(0, pl_n - vis_rows));
    var fit:   u8[..128] = [];
    var row_s: u8[>..]   = [];
    for vr in min(vis_rows, pl_n - off) {
        let idx = off + vr;
        let nm = kometa_ipc::ipc_text(m.playlists.names[idx][..], m.playlists.lens[idx]);
        let is_act = act_name.len > 0 && nm == act_name;
        let is_sel = idx == m.pl_sel;
        let mark = if is_sel && is_act { ">*" } else if is_act { " *" } else if is_sel { "> " } else { "  " };
        let avail = max(1, (list_r.width as i64) - 2);
        tui_utf8_truncate_dots(nm, avail, fit);
        row_s.clear();
        row_s.append(mark);
        row_s.append(fit[..]);
        let st = if is_sel && focused {
            g_ui_styles.sel_row
        } else if is_act {
            tui_ok_style()
        } else if is_sel {
            g_ui_styles.surface_warn
        } else {
            tui_deck_style()
        };
        let rr = loon::Rect { list_r.x, list_r.y + (vr as i32), list_r.width, 1 };
        loon::fill(frame, rr, st);
        loon::text(frame, rr, rr.x, rr.y, row_s[..], st);
    }
}

fn tui_draw_now_playing_card(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let box = loon::panel(frame, area, " Now Playing ", tui_border_idle_style());
    let dsp_lbl = "[D] DSP Tools";
    let d_w = dsp_lbl.len as i32;
    let d_x = area.x + area.width - 2 - d_w;
    if area.height >= 1 && d_x >= area.x + 15 {
        m.q_dsp_btn_rect = loon::Rect { d_x, area.y, d_w, 1 };
        let dst = if m.show_dsp_modal { g_ui_styles.sel_row } else { g_ui_styles.surface_accent };
        loon::text(frame, area, d_x, area.y, dsp_lbl, dst);
    }
    guard box.width >= 8 && box.height >= 2 else { return; }

    let s .= m.snap;
    let uri = kometa_ipc::ipc_text(s.uri, s.uri_len);
    let _ = tui_cover_ensure_loaded(g_cover_cache, uri, COVER_MAX_DIM, COVER_MAX_DIM);
    let tag .= g_cover_cache.tag;

    let art_h = min(box.height, 8);
    let art_w = min(art_h * 2, max(0, box.width / 2 - 2));
    var meta_r = box;
    if box.width >= 26 && art_w >= 6 && art_h >= 3 {
        let art_r = loon::Rect { box.x, box.y, art_w, art_h };
        tui_cover_draw_from_cache(frame, art_r, g_cover_cache, s.playing && !s.paused, m.ui_tick, g_cover_surface);
        meta_r = loon::Rect { box.x + art_w + 2, box.y, max(1, box.width - art_w - 2), box.height };
    }

    let t_title = kometa::title_slice(tag);
    let t_art = kometa::artist_slice(tag);
    let t_alb = kometa::album_slice(tag);
    let t_yr = kometa::year_slice(tag);
    let title_src = if s.icy_title_len > 0 {
        kometa_ipc::ipc_text(s.icy_title, s.icy_title_len)
    } else if t_title.len > 0 {
        t_title
    } else {
        tui_track_display_name(s)
    };
    let mw = max(1, meta_r.width as i64);
    var line_buf: u8[..512] = [];
    tui_marquee_window(title_src, mw, m.ui_tick, m.title_marquee_gen, line_buf);
    loon::text(frame, meta_r, meta_r.x, meta_r.y, line_buf[..], tui_cream_style());

    let art_src = if t_art.len > 0 {
        t_art
    } else if s.is_live {
        "Live Radio Stream"
    } else {
        "Unknown Artist"
    };
    tui_utf8_truncate_dots(art_src, mw, line_buf);
    loon::text(frame, meta_r, meta_r.x, meta_r.y + 1, line_buf[..], tui_accent_style());

    if meta_r.height >= 3 {
        var alb_s: u8[>..] = [];
        if t_alb.len > 0 && t_yr.len > 0 {
            alb_s.append(str(t_alb, " (", t_yr, ")"));
        } else if t_alb.len > 0 {
            alb_s.append(t_alb);
        } else if t_yr.len > 0 {
            alb_s.append(t_yr);
        } else {
            alb_s.append("--");
        }
        tui_utf8_truncate_dots(alb_s[..], mw, line_buf);
        loon::text(frame, meta_r, meta_r.x, meta_r.y + 2, line_buf[..], tui_deck_style());
    }
    if meta_r.height >= 4 {
        let fmt_s = if s.format_len > 0 { kometa_ipc::ipc_text(s.format_name, s.format_len) } else { "PCM" };
        let sr_hz = if tag.sample_rate_hz > 0 { tag.sample_rate_hz } else { s.sample_rate };
        let ch_n = if tag.channels > 0 { tag.channels } else { s.channels };
        let bd_n = if s.bit_depth > 0 { s.bit_depth } else { tag.bit_depth };
        let kbps_n = if s.bitrate_kbps > 0 { s.bitrate_kbps } else { tag.bitrate_kbps };
        var spec: u8[>..] = [];
        spec.append(fmt_s);
        if sr_hz > 0 {
            let rem = (sr_hz % 1000) / 100;
            if rem == 0 {
                spec.append(str(" · ", sr_hz / 1000, "kHz"));
            } else {
                spec.append(str(" · ", sr_hz / 1000, ".", rem, "kHz"));
            }
        }
        if bd_n > 0 { spec.append(str(" · ", bd_n, "-bit")); }
        if kbps_n > 0 { spec.append(str(" · ", kbps_n, "kbps")); }
        if ch_n > 0 { spec.append(str(" · ", ch_n, "ch")); }
        tui_utf8_truncate_dots(spec[..], mw, line_buf);
        loon::text(frame, meta_r, meta_r.x, meta_r.y + 3, line_buf[..], tui_dim_style());
    }
    if meta_r.height >= 5 {
        let u_disp = if uri.len > 0 { uri } else { "(no source)" };
        tui_utf8_truncate_dots(u_disp, mw, line_buf);
        loon::text(frame, meta_r, meta_r.x, meta_r.y + 4, line_buf[..], tui_dim_style());
    }
    if meta_r.height >= 6 {
        let cue_s = if s.cued_active { kometa_ipc::ipc_text(s.cued_title, s.cued_title_len) } else { "--" };
        let st_s = if s.cued_active {
            str("Deck B: ", cue_s)
        } else {
            str("XF:", s.crossfade_ms, "ms · Lim:", if s.limiter_enabled { "ON" } else { "OFF" })
        };
        tui_utf8_truncate_dots(st_s[..], mw, line_buf);
        loon::text(frame, meta_r, meta_r.x, meta_r.y + 5, line_buf[..], if s.cued_active { tui_accent_style() } else { tui_dim_style() });
    }
}

fn tui_draw_file_browser(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    let f_browser = m.q_focus == QueueSubFocus.FileBrowser && !m.show_dsp_modal;
    let f_path = (m.q_focus == QueueSubFocus.BrowserPath || m.browser_path_edit) && !m.show_dsp_modal;
    let p_box = loon::panel(frame, area, " File Browser (Enter Open | a Queue | B Cue) ", if f_browser || f_path { tui_cream_style() } else { tui_border_idle_style() });
    tui_browser_ensure_ready(m);
    guard p_box.width >= 10 && p_box.height >= 3 else { return; }

    var bx = p_box.x;
    let by = p_box.y;
    let right_lim = p_box.x + p_box.width;
    let drv_st = if g_browser.in_drives { g_ui_styles.sel_row } else { g_ui_styles.surface_accent };
    if bx + 8 <= right_lim {
        m.q_drives_btn_rect = loon::Rect { bx, by, 8, 1 };
        loon::text(frame, p_box, bx, by, "[Drives]", drv_st);
        bx += 9;
    }
    if bx + 7 <= right_lim {
        m.q_music_btn_rect = loon::Rect { bx, by, 7, 1 };
        loon::text(frame, p_box, bx, by, "[Music]", g_ui_styles.surface_dim);
        bx += 8;
    }
    if bx + 6 <= right_lim {
        m.q_home_btn_rect = loon::Rect { bx, by, 6, 1 };
        loon::text(frame, p_box, bx, by, "[Home]", g_ui_styles.surface_dim);
        bx += 7;
    }
    let flt_lbl = if m.browser_filter_all { "[All]" } else { "[Media]" };
    let fw = flt_lbl.len as i32;
    if bx + fw <= right_lim {
        m.q_all_btn_rect = loon::Rect { bx, by, fw, 1 };
        loon::text(frame, p_box, bx, by, flt_lbl, if m.browser_filter_all { g_ui_styles.surface_warn } else { g_ui_styles.surface_dim });
    }

    m.q_path_rect = loon::Rect { p_box.x, p_box.y + 1, p_box.width, 1 };
    loon::fill(frame, m.q_path_rect, tui_surface_style());
    loon::text(frame, m.q_path_rect, p_box.x, p_box.y + 1, "Path: ", if f_path { tui_cream_style() } else { g_ui_styles.surface_dim });
    let ed_x = p_box.x + 6;
    let ed_w = max(0, p_box.width - 6);
    if m.browser_path_edit && ed_w >= 4 {
        loon::editor_draw(frame, loon::Rect { ed_x, p_box.y + 1, ed_w, 1 }, g_path_editor, loon::EditorOptions {
            placeholder: "Enter folder path...",
            focused:     f_path,
            style:       tui_surface_style(),
            ..
        });
    } else if ed_w >= 1 {
        var p_fit: u8[..512] = [];
        tui_utf8_truncate_dots(g_browser.dir[..], ed_w, p_fit);
        loon::text(frame, m.q_path_rect, ed_x, p_box.y + 1, p_fit[..], tui_surface_style());
    }

    let list_r = loon::Rect { p_box.x, p_box.y + 2, p_box.width, max(0, p_box.height - 2) };
    m.q_browser_rect = list_r;
    m.picker_rect = list_r;
    guard list_r.height >= 1 else { return; }

    let bn = g_browser.entries.len;
    if bn == 0 {
        g_browser.selected = 0;
        g_browser.offset = 0;
        m.browser_scroll = 0;
        loon::text(frame, list_r, list_r.x, list_r.y, "Empty directory (f: All | d: Drives)", tui_dim_style());
        return;
    }

    let vis_rows = max(1, list_r.height as i64);
    g_browser.selected = clamp(g_browser.selected, 0, bn - 1);
    m.browser_scroll = clamp(m.browser_scroll, max(0, g_browser.selected - vis_rows + 1), min(g_browser.selected, max(0, bn - vis_rows)));
    g_browser.offset = m.browser_scroll;

    var fit_name: u8[..512] = [];
    var row_s:    u8[..640] = [];
    for vr in min(vis_rows, bn - m.browser_scroll) {
        let idx = m.browser_scroll + vr;
        let e = g_browser.entries[idx];
        let name = g_browser.names[e.start..e.end];
        let prefix = if e.is_drv { "[DRV] " } else if e.is_dir { "[DIR] " } else { "      " };
        let is_sel = idx == g_browser.selected;
        let max_cols = max(1, list_r.width - prefix.len);
        if is_sel {
            tui_marquee_window(name, max_cols, m.ui_tick, m.browser_marquee_gen, fit_name);
        } else {
            tui_utf8_truncate_dots(name, max_cols, fit_name);
        }
        row_s.clear();
        row_s.append(prefix);
        row_s.append(fit_name[..]);
        let st = if is_sel && f_browser {
            g_ui_styles.sel_row
        } else if is_sel {
            g_ui_styles.surface_warn
        } else if e.is_dir {
            tui_accent_style()
        } else {
            tui_deck_style()
        };
        let rr = loon::Rect { list_r.x, list_r.y + (vr as i32), list_r.width, 1 };
        loon::fill(frame, rr, st);
        loon::text(frame, rr, rr.x, rr.y, row_s[..], st);
    }
}

fn tui_dsp_pill(
    frame: loon::Frame&,
    clip:  loon::Rect,
    x:     i32,
    y:     i32,
    lbl:   const u8[:],
    st:    loon::Style,
    out_r: loon::Rect&,
) -> i32 {
    let w = lbl.len as i32;
    if y >= clip.y && y < clip.y + clip.height && x + w <= clip.x + clip.width {
        out_r = loon::Rect { x, y, w, 1 };
        loon::text(frame, clip, x, y, lbl, st);
    }
    return x + w + 2;
}

fn tui_draw_dsp_modal(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    let want_w = min(area.width, 68);
    let want_h = min(area.height, 12);
    guard want_w >= 24 && want_h >= 6 else { return; }
    let modal = loon::Rect {
        area.x + max(0, (area.width - want_w) / 2),
        area.y + max(0, (area.height - want_h) / 2),
        want_w,
        want_h,
    };
    m.q_dsp_modal_rect = modal;
    loon::fill(frame, modal, tui_surface_style());
    let box = loon::panel(frame, modal, " DSP & Audio Tools ", tui_cream_style());
    let close_lbl = "[Esc/X Close]";
    let cw = close_lbl.len as i32;
    let cx = modal.x + modal.width - 2 - cw;
    if cx >= modal.x + 20 {
        m.q_dsp_close_rect = loon::Rect { cx, modal.y, cw, 1 };
        loon::text(frame, modal, cx, modal.y, close_lbl, g_ui_styles.badge_pause);
    }
    guard box.width >= 20 && box.height >= 4 else { return; }

    let s .= m.snap;
    let on_st = g_ui_styles.surface_ok;
    let off_st = g_ui_styles.surface_dim;
    let act_st = g_ui_styles.surface_accent;
    let wrn_st = g_ui_styles.surface_warn;

    var x = box.x;
    x = tui_dsp_pill(frame, box, x, box.y, if s.pitch_preserve { "[w]Pitch:ON " } else { "[w]Pitch:OFF" }, if s.pitch_preserve { on_st } else { off_st }, m.q_dsp_ctrl_rects[0]);
    x = tui_dsp_pill(frame, box, x, box.y, if s.lufs_norm { "[l]Norm:ON " } else { "[l]Norm:OFF" }, if s.lufs_norm { on_st } else { off_st }, m.q_dsp_ctrl_rects[1]);
    let _ = tui_dsp_pill(frame, box, x, box.y, if s.limiter_enabled { "[k]Lim:ON " } else { "[k]Lim:OFF" }, if s.limiter_enabled { on_st } else { off_st }, m.q_dsp_ctrl_rects[2]);

    x = box.x;
    x = tui_dsp_pill(frame, box, x, box.y + 1, if s.silence_trim { "[t]Trim:ON " } else { "[t]Trim:OFF" }, if s.silence_trim { on_st } else { off_st }, m.q_dsp_ctrl_rects[3]);
    let _ = tui_dsp_pill(frame, box, x, box.y + 1, if s.vis_tap_pre_eq { "[v]Tap:Pre " } else { "[v]Tap:Post" }, act_st, m.q_dsp_ctrl_rects[6]);

    x = box.x;
    let curve_s = if s.crossfade_curve == 1 { "[c]Curve:Lin  " } else { "[c]Curve:EqPow" };
    x = tui_dsp_pill(frame, box, x, box.y + 2, curve_s, tui_surface_style(), m.q_dsp_ctrl_rects[4]);
    let xf_s = str("[{/}]XF:", s.crossfade_ms, "ms");
    let _ = tui_dsp_pill(frame, box, x, box.y + 2, xf_s[..], act_st, m.q_dsp_ctrl_rects[5]);

    x = box.x;
    let gen_s = if s.gen_active { "[g]Gen:RUN " } else { "[g]Gen:STOP" };
    x = tui_dsp_pill(frame, box, x, box.y + 3, gen_s, if s.gen_active { on_st } else { off_st }, m.q_dsp_ctrl_rects[7]);
    let wave_s = str("[G]Wave:", tui_gen_label(m.selected_gen));
    let _ = tui_dsp_pill(frame, box, x, box.y + 3, wave_s[..], if s.gen_active { on_st } else { tui_surface_style() }, m.q_dsp_ctrl_rects[8]);

    if box.height >= 5 {
        x = box.x;
        x = tui_dsp_pill(frame, box, x, box.y + 4, if s.recording { "[o]Rec:ON " } else { "[o]Rec:OFF" }, if s.recording { tui_clip_style() } else { off_st }, m.q_dsp_ctrl_rects[9]);
        let clip_s = str("[O]Clip(B):", s.clip_count);
        x = tui_dsp_pill(frame, box, x, box.y + 4, clip_s[..], wrn_st, m.q_dsp_ctrl_rects[10]);
        let cue_s = if s.cued_active { kometa_ipc::ipc_text(s.cued_title, s.cued_title_len) } else { "--" };
        var short_cue: u8[..64] = [];
        tui_utf8_truncate_dots(cue_s, 14, short_cue);
        let swap_s = str("[W]Swap:", short_cue[..]);
        let _ = tui_dsp_pill(frame, box, x, box.y + 4, swap_s[..], if s.cued_active { act_st } else { tui_surface_style() }, m.q_dsp_ctrl_rects[11]);
    }
    if box.height >= 7 {
        loon::text(frame, box, box.x, box.y + 6, "Click controls or press shortcut keys | [{/}]XF: left - / right +", off_st);
    }
}

fn tui_draw_sources_right(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    loon::fill(frame, area, tui_deck_style());
    guard area.width >= 8 && area.height >= 4 else { return; }

    var np_rect = loon::Rect { .. };
    var bot_rect = area;
    if area.height >= 12 {
        let avail_h = area.height - 1;
        let min_top = min(5, avail_h / 2);
        let max_top = max(min_top, avail_h - min(6, avail_h / 2));
        let pct = clamp(m.q_right_split_pct, VIS_Q_RIGHT_SPLIT_MIN, VIS_Q_RIGHT_SPLIT_MAX);
        let top_h = clamp((avail_h * pct + 50) / 100, min_top, max_top);
        np_rect = loon::Rect { area.x, area.y, area.width, top_h };
        m.q_rdiv_rect = loon::Rect { area.x, area.y + top_h, area.width, 1 };
        bot_rect = loon::Rect { area.x, area.y + top_h + 1, area.width, avail_h - top_h };
        tui_draw_now_playing_card(frame, np_rect, m);
        let rdiv_st = if m.mouse_drag == MouseDragTarget.QueueRightDivider { tui_cream_style() } else { tui_border_idle_style() };
        var hrule: u8[..512] = [];
        let rn = min(area.width as i64, 170);
        for _ in rn { hrule.append("─"); }
        loon::fill(frame, m.q_rdiv_rect, tui_deck_style());
        loon::text(frame, m.q_rdiv_rect, m.q_rdiv_rect.x, m.q_rdiv_rect.y, hrule[..], rdiv_st);
    } else {
        m.q_rdiv_rect = loon::Rect { .. };
    }

    var brows: loon::Rect[>..] = [];
    let ed_h: i32 = if bot_rect.height >= 7 { 3 } else if bot_rect.height >= 4 { 2 } else { 1 };
    loon::split(bot_rect, loon::Axis.Vertical, [loon::flex(), loon::fixed(ed_h as! u16)], brows);

    tui_draw_file_browser(frame, brows[0], m);

    let f_url = m.q_focus == QueueSubFocus.UrlInput && !m.show_dsp_modal;
    m.url_rect = brows[1];
    let u_box = loon::panel(frame, brows[1], " Stream URL / .m3u8 (Enter Open) ", if f_url { tui_cream_style() } else { tui_border_idle_style() });
    if u_box.width >= 6 && u_box.height >= 1 {
        loon::editor_draw(frame, u_box, g_url_editor, loon::EditorOptions {
            placeholder: "http://host:port/radio.mp3 or .m3u8",
            focused:     f_url,
            style:       tui_surface_style(),
            ..
        });
    }
}

fn tui_draw_sources_left(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    if area.height >= 10 {
        let pl_h: i32 = clamp(area.height / 3, 5, 8);
        var lrows: loon::Rect[>..] = [];
        loon::split(area, loon::Axis.Vertical, [loon::flex(), loon::fixed(pl_h as! u16)], lrows);
        tui_draw_queue_list(frame, lrows[0], m);
        tui_draw_playlists_pane(frame, lrows[1], m);
    } else {
        tui_draw_queue_list(frame, area, m);
    }
}

// Draws View 3 (`Queue & Sources`).
fn tui_draw_queue_view(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    m.q_view_rect = area;
    if area.width >= 64 {
        let avail_w = area.width - 1;
        let min_l = min(20, avail_w / 2);
        let max_l = max(min_l, avail_w - min(22, avail_w / 2));
        let pct = clamp(m.q_split_pct, VIS_Q_SPLIT_MIN, VIS_Q_SPLIT_MAX);
        let left_w = clamp((avail_w * pct + 50) / 100, min_l, max_l);
        let left_r = loon::Rect { area.x, area.y, left_w, area.height };
        m.q_div_rect = loon::Rect { area.x + left_w, area.y, 1, area.height };
        let right_r = loon::Rect { area.x + left_w + 1, area.y, avail_w - left_w, area.height };
        m.q_right_rect = right_r;

        tui_draw_sources_left(frame, left_r, m);
        let div_st = if m.mouse_drag == MouseDragTarget.QueueDivider { tui_cream_style() } else { tui_border_idle_style() };
        loon::fill(frame, m.q_div_rect, tui_deck_style());
        for dy in area.height {
            loon::text(frame, m.q_div_rect, m.q_div_rect.x, area.y + dy, "│", div_st);
        }
        tui_draw_sources_right(frame, right_r, m);
    } else {
        var rows: loon::Rect[>..] = [];
        loon::split(area, loon::Axis.Vertical, [loon::flex(4), loon::flex(6)], rows);
        m.q_div_rect = loon::Rect { .. };
        m.q_right_rect = rows[1];
        tui_draw_sources_left(frame, rows[0], m);
        tui_draw_sources_right(frame, rows[1], m);
    }

    if m.show_dsp_modal {
        tui_draw_dsp_modal(frame, area, m);
    }
}
