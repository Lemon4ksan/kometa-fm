// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Sans-IO playlist parser/formatter (.m3u/.m3u8) and fixed-capacity track queue.
// Zero heap allocations, zero OS/socket calls, zero extra data stacks.
namespace kometa;

import std;

const PLAYLIST_MAX_ITEMS: i64 = 128;
const PLAYLIST_URI_CAP:   i64 = 256;
const PLAYLIST_TITLE_CAP: i64 = 128;

// Playback loop behavior when advancing tracks.
enum RepeatMode {
    Off,
    All,
    One,
}

// Bounded metadata entry for one local file or live HTTP/ICY/HLS stream in `PlaylistQueue`.
struct PlaylistItem {
    uri:         u8[..PLAYLIST_URI_CAP]   = [],
    title:       u8[..PLAYLIST_TITLE_CAP] = [],
    duration_ms: u64                      = 0,
    is_stream:   bool                     = false,
}

// Zero-copy slice view of `item.uri`.
inline fn uri_slice(item: const PlaylistItem&) -> const u8[:] {
    return item.uri[..];
}

// Zero-copy slice view of `item.title`.
inline fn title_slice(item: const PlaylistItem&) -> const u8[:] {
    return item.title[..];
}

// Zero-allocation track queue with playback permutation (`order`), repeat, and deterministic shuffle.
root struct PlaylistQueue {
    items:   PlaylistItem[PLAYLIST_MAX_ITEMS] = [PlaylistItem { .. }; PLAYLIST_MAX_ITEMS],
    len:     i64                              = 0,
    order:   i64[PLAYLIST_MAX_ITEMS]          = [0; PLAYLIST_MAX_ITEMS],
    cursor:  i64                              = -1,
    shuffle: bool                             = false,
    repeat:  RepeatMode                       = RepeatMode.Off,
}

inline fn playlist_ascii_lower(b: u8) -> u8 {
    if b >= 'A' && b <= 'Z' {
        return b + 32;
    }
    return b;
}

checkfree fn playlist_starts_with_ci(s: const u8[:], lit_lower: const u8[:]) -> bool {
    guard s.len >= lit_lower.len else { return false; }
    for i in lit_lower.len {
        if playlist_ascii_lower(s[i]) != lit_lower[i] {
            return false;
        }
    }
    return true;
}

// Returns true when `uri` uses a network audio scheme (`http://`, `https://`, `icy://`, `icecast://`, `rtsp://`).
fn playlist_is_stream_uri(uri: const u8[:]) -> bool {
    return playlist_starts_with_ci(uri, "http://")
        || playlist_starts_with_ci(uri, "https://")
        || playlist_starts_with_ci(uri, "icy://")
        || playlist_starts_with_ci(uri, "icecast://")
        || playlist_starts_with_ci(uri, "rtsp://");
}

inline fn playlist_is_abs_path(uri: const u8[:]) -> bool {
    if uri.len == 0 {
        return false;
    }
    if uri[0] == '/' || uri[0] == '\\' {
        return true;
    }
    if uri.len >= 3 && uri[1] == ':' && (uri[2] == '/' || uri[2] == '\\')
        && ((uri[0] >= 'A' && uri[0] <= 'Z') || (uri[0] >= 'a' && uri[0] <= 'z')) {
        return true;
    }
    return false;
}

inline fn playlist_norm_slash(b: u8) -> u8 {
    return if b == '\\' { '/' } else { b };
}

// Clamps a UTF-8 byte length <= `max_len` without splitting multi-byte sequences.
checkfree fn playlist_utf8_prefix_len(src: const u8[:], max_len: i64) -> i64 {
    if src.len <= max_len {
        return src.len;
    }
    var n = max_len;
    while n > 0 && (src[n] & 0xC0) == 0x80 {
        n -= 1;
    }
    return n;
}

fn playlist_splitmix64(state: u64&) -> u64 {
    state += 0x9E37_79B9_7F4A_7C15;
    var z = state;
    z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9;
    z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EB;
    return z ^ (z >> 31);
}

// Resets all items, order, shuffle, and repeat settings to empty defaults.
fn reset(q: PlaylistQueue&) {
    q.len = 0;
    q.cursor = -1;
    q.shuffle = false;
    q.repeat = RepeatMode.Off;
    for i in PLAYLIST_MAX_ITEMS {
        q.order[i] = 0;
    }
}

// Removes all tracks from `q` while preserving `shuffle` and `repeat` modes.
fn clear(q: PlaylistQueue&) {
    q.len = 0;
    q.cursor = -1;
}

// Appends a track to `q` and selects it if `q` was empty.
// Returns `false` cleanly if `q` is full or `uri` is empty / exceeds `PLAYLIST_URI_CAP`.
fn add(q: PlaylistQueue&, uri: const u8[:], title: const u8[:] = "", duration_ms: u64 = 0) -> bool {
    guard q.len >= 0 && q.len < PLAYLIST_MAX_ITEMS else { return false; }
    guard uri.len > 0 && uri.len <= PLAYLIST_URI_CAP else { return false; }

    let idx = q.len;
    q.items[idx] = PlaylistItem { .. };
    for i in uri.len {
        q.items[idx].uri.push(uri[i]);
    }

    let title_n = playlist_utf8_prefix_len(title, PLAYLIST_TITLE_CAP);
    for i in title_n {
        q.items[idx].title.push(title[i]);
    }
    q.items[idx].duration_ms = duration_ms;
    q.items[idx].is_stream = playlist_is_stream_uri(uri);

    q.order[idx] = idx;
    q.len = idx + 1;
    if q.cursor < 0 {
        q.cursor = 0;
    }
    return true;
}

// Updates resolved metadata (`title`, `duration_ms`) for backing item `item_idx`.
fn set_item_meta(q: PlaylistQueue&, item_idx: i64, title: const u8[:], duration_ms: u64) {
    guard item_idx >= 0 && item_idx < q.len else { return; }
    if title.len > 0 && q.items[item_idx].title.len == 0 {
        let title_n = playlist_utf8_prefix_len(title, PLAYLIST_TITLE_CAP);
        for i in title_n {
            q.items[item_idx].title.push(title[i]);
        }
    }
    if duration_ms > 0 && q.items[item_idx].duration_ms == 0 {
        q.items[item_idx].duration_ms = duration_ms;
    }
}

// Selects playback order position `pos` (`0..q.len`). Returns `false` if out of range.
fn select(q: PlaylistQueue&, pos: i64) -> bool {
    guard pos >= 0 && pos < q.len else { return false; }
    q.cursor = pos;
    return true;
}

// Updates the repeat mode (`Off`, `All`, `One`).
fn set_repeat(q: PlaylistQueue&, mode: RepeatMode) {
    q.repeat = mode;
}

struct PlaylistU64Val {
    v: u64 = 0,
}

struct PlaylistExtinfAccum {
    dur_ms: u64 = 0,
    secs:   u64 = 0,
}

// Enables or disables deterministic Fisher-Yates shuffle on `q.order`.
// Preserves the currently active track (pinned to `order[0]` when enabling shuffle).
fn set_shuffle(q: PlaylistQueue&, enabled: bool, seed: u64) {
    let active_item: i64 = if q.cursor >= 0 && q.cursor < q.len { q.order[q.cursor] } else { -1 };
    q.shuffle = enabled;
    if q.len <= 0 {
        q.cursor = -1;
        return;
    }

    for i in q.len {
        q.order[i] = i;
    }
    if !enabled {
        q.cursor = if active_item >= 0 && active_item < q.len { active_item } else { 0 };
        return;
    }

    var prng = PlaylistU64Val {
        v: if seed != 0 { seed } else { 0x9E37_79B9_7F4A_7C15 },
    };
    var start_pos: i64 = 0;
    if active_item >= 0 && active_item < q.len {
        q.order[0] = active_item;
        q.order[active_item] = 0;
        q.cursor = 0;
        start_pos = 1;
    } else {
        q.cursor = 0;
    }

    var i = q.len - 1;
    while i > start_pos {
        let span: u64 = (i - start_pos + 1) as! u64;
        let pick = start_pos + ((playlist_splitmix64(prng.v) % span) as! i64);
        let tmp = q.order[i];
        q.order[i] = q.order[pick];
        q.order[pick] = tmp;
        i -= 1;
    }
}

// Moves playback order entry from `from_pos` to `to_pos`, keeping the active track pinned.
fn move(q: PlaylistQueue&, from_pos: i64, to_pos: i64) -> bool {
    guard from_pos >= 0 && from_pos < q.len && to_pos >= 0 && to_pos < q.len else {
        return false;
    }
    if from_pos == to_pos {
        return true;
    }
    let active_item: i64 = if q.cursor >= 0 && q.cursor < q.len { q.order[q.cursor] } else { -1 };
    let moved = q.order[from_pos];
    if from_pos < to_pos {
        var i = from_pos;
        while i < to_pos {
            q.order[i] = q.order[i + 1];
            i += 1;
        }
    } else {
        var i = from_pos;
        while i > to_pos {
            q.order[i] = q.order[i - 1];
            i -= 1;
        }
    }
    q.order[to_pos] = moved;

    if active_item >= 0 {
        for i in q.len {
            if q.order[i] == active_item {
                q.cursor = i;
                break;
            }
        }
    }
    return true;
}

// Removes track at physical `item_idx` (`0..q.len`), updating `order` and `cursor` consistently.
fn remove_at(q: PlaylistQueue&, item_idx: i64) -> bool {
    guard item_idx >= 0 && item_idx < q.len else { return false; }

    let old_cursor = q.cursor;
    let old_active: i64 = if old_cursor >= 0 && old_cursor < q.len { q.order[old_cursor] } else { -1 };

    let new_len = q.len - 1;
    for i in item_idx..new_len {
        q.items[i] = q.items[i + 1];
    }
    q.items[new_len] = PlaylistItem { .. };

    var write_pos: i64 = 0;
    for p in q.len {
        let idx = q.order[p];
        if idx == item_idx {
            continue;
        }
        q.order[write_pos] = if idx > item_idx { idx - 1 } else { idx };
        write_pos += 1;
    }
    q.order[new_len] = 0;
    q.len = new_len;

    if new_len == 0 {
        q.cursor = -1;
        return true;
    }
    if old_active == item_idx || old_active < 0 {
        q.cursor = clamp(old_cursor, 0, new_len - 1);
        return true;
    }
    let mapped_active = if old_active > item_idx { old_active - 1 } else { old_active };
    for p in new_len {
        if q.order[p] == mapped_active {
            q.cursor = p;
            return true;
        }
    }
    q.cursor = 0;
    return true;
}

// Removes track at playback order position `pos` (`0..q.len`).
fn remove_order_at(q: PlaylistQueue&, pos: i64) -> bool {
    guard pos >= 0 && pos < q.len else { return false; }
    return q.remove_at(q.order[pos]);
}

// Returns the currently selected `PlaylistItem`, or `(PlaylistItem{..}, false)` when empty.
fn current(q: const PlaylistQueue&) -> PlaylistItem, bool {
    guard q.len > 0 && q.cursor >= 0 && q.cursor < q.len else {
        return PlaylistItem { .. }, false;
    }
    let item_idx = q.order[q.cursor];
    guard item_idx >= 0 && item_idx < q.len else {
        return PlaylistItem { .. }, false;
    }
    return q.items[item_idx], true;
}

// Advances the cursor to the next track (`auto_advance == true` honors `RepeatMode.One`).
// Returns `(item, false)` if the queue is empty or reached the end under `RepeatMode.Off`.
fn advance_next(q: PlaylistQueue&, auto_advance: bool) -> PlaylistItem, bool {
    guard q.len > 0 else { return PlaylistItem { .. }, false; }
    if q.cursor < 0 || q.cursor >= q.len {
        q.cursor = 0;
        return q.current();
    }
    if auto_advance && q.repeat == RepeatMode.One {
        return q.current();
    }
    if q.cursor + 1 < q.len {
        q.cursor += 1;
        return q.current();
    }
    if q.repeat == RepeatMode.All {
        q.cursor = 0;
        return q.current();
    }
    return PlaylistItem { .. }, false;
}

// Moves the cursor to the previous track (wrapping around only under `RepeatMode.All`).
fn advance_prev(q: PlaylistQueue&) -> PlaylistItem, bool {
    guard q.len > 0 else { return PlaylistItem { .. }, false; }
    if q.cursor <= 0 {
        if q.repeat == RepeatMode.All {
            q.cursor = q.len - 1;
            return q.current();
        }
        return PlaylistItem { .. }, false;
    }
    q.cursor -= 1;
    return q.current();
}

// ---- M3U / M3U8 local playlist parser & formatter --------------------------

fn playlist_trim_ws(src: const u8[:]) -> const u8[:] {
    var s: i64 = 0;
    var e = src.len;
    while s < e && (src[s] == ' ' || src[s] == '\t' || src[s] == '\r') {
        s += 1;
    }
    while e > s && (src[e - 1] == ' ' || src[e - 1] == '\t' || src[e - 1] == '\r') {
        e -= 1;
    }
    return src[s..e];
}

fn playlist_parse_extinf(line: const u8[:]) -> u64, const u8[:] {
    // Strip "#EXTINF:" (8 bytes).
    guard playlist_starts_with_ci(line, "#extinf:") else { return 0, ""; }
    let body = line[8..];
    var comma: i64 = -1;
    for i in body.len {
        if body[i] == ',' {
            comma = i;
            break;
        }
    }
    let dur_slice = if comma >= 0 { playlist_trim_ws(body[..comma]) } else { playlist_trim_ws(body) };
    let title = if comma >= 0 && comma + 1 <= body.len {
        playlist_trim_ws(body[comma + 1..])
    } else {
        ""
    };

    var acc = PlaylistExtinfAccum {};
    if dur_slice.len > 0 && dur_slice[0] != '-' {
        var valid_num = false;
        let max_u64: u64 = 0xFFFF_FFFF_FFFF_FFFF;
        for i in dur_slice.len {
            let b = dur_slice[i];
            if b >= '0' && b <= '9' {
                let d: u64 = b - '0';
                if acc.secs > (max_u64 - d) / 10 {
                    acc.secs = max_u64;
                } else {
                    acc.secs = acc.secs * 10 + d;
                }
                valid_num = true;
            } else {
                break;
            }
        }
        if valid_num {
            acc.dur_ms = if acc.secs <= max_u64 / 1000 { acc.secs * 1000 } else { max_u64 };
        }
    }
    return acc.dur_ms, title;
}

fn playlist_resolve_uri(
    raw_uri:  const u8[:],
    base_dir: const u8[:],
    out:      u8[..PLAYLIST_URI_CAP]&,
) -> bool {
    out.clear();
    if playlist_is_stream_uri(raw_uri) || playlist_is_abs_path(raw_uri) || base_dir.len == 0 {
        guard raw_uri.len <= PLAYLIST_URI_CAP else { return false; }
        let is_stream = playlist_is_stream_uri(raw_uri);
        for i in raw_uri.len {
            let b = if is_stream { raw_uri[i] } else { playlist_norm_slash(raw_uri[i]) };
            out.push(b);
        }
        return true;
    }

    var base_end = base_dir.len;
    while base_end > 0 && (base_dir[base_end - 1] == '/' || base_dir[base_end - 1] == '\\') {
        base_end -= 1;
    }
    let total = base_end + 1 + raw_uri.len;
    guard total <= PLAYLIST_URI_CAP else { return false; }
    for i in base_end {
        out.push(playlist_norm_slash(base_dir[i]));
    }
    out.push('/');
    for i in raw_uri.len {
        out.push(playlist_norm_slash(raw_uri[i]));
    }
    return true;
}

// Parses `.m3u` or local `.m3u8` track list bytes into `q` transactionally (appending entries).
// Joins relative file URIs against `base_dir` while leaving `http://`/`https://`/`icy://` untouched.
// Rolls back newly appended tracks if any entry exceeds capacity and returns `(added_count, ok)`.
//
// Example:
//   let n, ok = kometa::playlist_parse_m3u(m3u_bytes, "D:/Music", queue);
fn playlist_parse_m3u(src: const u8[:], base_dir: const u8[:], q: PlaylistQueue&) -> i64, bool {
    let start_len = q.len;
    let start_cursor = q.cursor;
    var committed = false;
    defer if !committed {
        let qn = min(q.len, PLAYLIST_MAX_ITEMS);
        for i in start_len..qn {
            q.items[i] = PlaylistItem { .. };
            q.order[i] = 0;
        }
        q.len = start_len;
        q.cursor = start_cursor;
    }

    let n = src.len;
    var pos: i64 = 0;
    if n >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
        pos = 3;
    }

    var m3u_dur = PlaylistU64Val {};
    var pending_title: u8[..PLAYLIST_TITLE_CAP] = [];
    var resolved:      u8[..PLAYLIST_URI_CAP]   = [];
    var added:         i64                      = 0;

    while pos < n {
        var line_end = pos;
        while line_end < n && src[line_end] != '\n' {
            line_end += 1;
        }
        let line = playlist_trim_ws(src[pos..line_end]);
        pos = if line_end < n { line_end + 1 } else { n };

        if line.len == 0 {
            continue;
        }
        if line[0] == '#' {
            if playlist_starts_with_ci(line, "#extinf:") {
                let dms, tslice = playlist_parse_extinf(line);
                m3u_dur.v = dms;
                pending_title.clear();
                let tn = playlist_utf8_prefix_len(tslice, PLAYLIST_TITLE_CAP);
                for i in tn {
                    pending_title.push(tslice[i]);
                }
            }
            continue;
        }

        guard playlist_resolve_uri(line, base_dir, resolved) else { return 0, false; }
        guard q.add(resolved[..], pending_title[..], m3u_dur.v) else { return 0, false; }
        m3u_dur.v = 0;
        pending_title.clear();
        added += 1;
    }

    committed = true;
    return added, true;
}

fn playlist_push_bytes<B>(out: B&, data: const u8[:]) -> bool {
    guard data.len <= out.cap - out.len else { return false; }
    for b in data {
        out.push(b);
    }
    return true;
}

fn playlist_push_u64<B>(out: B&, val: u64) -> bool {
    var digits: u8[24] = [0; 24];
    var n:      i64    = 0;
    var v = val;
    if v == 0 {
        return playlist_push_bytes(out, "0");
    }
    while v > 0 && n < 24 {
        digits[n] = ('0' as u8) + ((v % 10) as! u8);
        v /= 10;
        n += 1;
    }
    guard n <= out.cap - out.len else { return false; }
    var i = n - 1;
    while i >= 0 {
        out.push(digits[i]);
        i -= 1;
    }
    return true;
}

// Serializes `q` (in current playback order) into extended `#EXTM3U` text in `out`.
// Rolls `out` back transactionally on buffer overflow.
//
// Example:
//   var buf: u8[..4096] = [];
//   assert(kometa::playlist_format_m3u(queue, buf));
fn playlist_format_m3u<B>(q: const PlaylistQueue&, out: B&) -> bool {
    let start_len = out.len;
    var committed = false;
    defer if !committed {
        out.resize(start_len);
    }

    guard playlist_push_bytes(out, "#EXTM3U\n") else { return false; }
    for p in q.len {
        let item_idx = q.order[p];
        guard item_idx >= 0 && item_idx < q.len else { continue; }
        let dur_ms = q.items[item_idx].duration_ms;
        let has_meta = dur_ms > 0 || q.items[item_idx].title.len > 0 || q.items[item_idx].is_stream;
        if has_meta {
            guard playlist_push_bytes(out, "#EXTINF:") else { return false; }
            if dur_ms > 0 {
                guard playlist_push_u64(out, dur_ms / 1000) else { return false; }
            } else {
                guard playlist_push_bytes(out, "-1") else { return false; }
            }
            guard playlist_push_bytes(out, ",") else { return false; }
            guard playlist_push_bytes(out, q.items[item_idx].title[..]) else { return false; }
            guard playlist_push_bytes(out, "\n") else { return false; }
        }
        guard playlist_push_bytes(out, q.items[item_idx].uri[..]) else { return false; }
        guard playlist_push_bytes(out, "\n") else { return false; }
    }

    committed = true;
    return true;
}
