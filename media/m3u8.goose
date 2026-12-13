// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Zero-allocation HLS (.m3u8) Master & Media playlist cursor parser (RFC 8216).
namespace kometa;

import std;

const M3U8_BOM_0:   u8  = 0xEF;
const M3U8_BOM_1:   u8  = 0xBB;
const M3U8_BOM_2:   u8  = 0xBF;
const M3U8_BOM_LEN: i64 = 3;

const M3U8_BYTE_CR:    u8 = 0x0D;
const M3U8_BYTE_LF:    u8 = 0x0A;
const M3U8_BYTE_SP:    u8 = 0x20;
const M3U8_BYTE_TAB:   u8 = 0x09;
const M3U8_BYTE_HASH:  u8 = '#';
const M3U8_BYTE_COMMA: u8 = ',';
const M3U8_BYTE_EQ:    u8 = '=';
const M3U8_BYTE_QUOTE: u8 = '"';
const M3U8_BYTE_DOT:   u8 = '.';
const M3U8_BYTE_AT:    u8 = '@';
const M3U8_BYTE_ZERO:  u8 = '0';
const M3U8_BYTE_NINE:  u8 = '9';

const M3U8_MS_PER_SEC:         u64 = 1_000;
const M3U8_MAX_U32:            u64 = 0xFFFF_FFFF;
const M3U8_MAX_U64:            u64 = 0xFFFF_FFFF_FFFF_FFFF;
const M3U8_MAX_U64_DIV10:      u64 = 1_844_674_407_370_955_161;
const M3U8_MAX_U64_MOD10:      u64 = 5;
const M3U8_MAX_U64_DIV100_I64: i64 = 184_467_440_737_095_516;
const M3U8_MAX_DUR_DIV10_I64:  i64 = 1_844_674_407_370_955;
const M3U8_MAX_I64:            i64 = 9_223_372_036_854_775_807;
const M3U8_MAX_I64_U64:        u64 = 9_223_372_036_854_775_807;

const M3U8_TAG_EXTM3U:            const u8[:] = "#EXTM3U";
const M3U8_TAG_VERSION:           const u8[:] = "#EXT-X-VERSION:";
const M3U8_TAG_TARGETDURATION:    const u8[:] = "#EXT-X-TARGETDURATION:";
const M3U8_TAG_MEDIA_SEQUENCE:    const u8[:] = "#EXT-X-MEDIA-SEQUENCE:";
const M3U8_TAG_ENDLIST:           const u8[:] = "#EXT-X-ENDLIST";
const M3U8_TAG_DISCONTINUITY:     const u8[:] = "#EXT-X-DISCONTINUITY";
const M3U8_TAG_PROGRAM_DATE_TIME: const u8[:] = "#EXT-X-PROGRAM-DATE-TIME:";
const M3U8_TAG_BYTERANGE:         const u8[:] = "#EXT-X-BYTERANGE:";
const M3U8_TAG_EXTINF:            const u8[:] = "#EXTINF:";
const M3U8_TAG_STREAM_INF:        const u8[:] = "#EXT-X-STREAM-INF:";
const M3U8_TAG_MAP:               const u8[:] = "#EXT-X-MAP:";

const M3U8_ATTR_BANDWIDTH:     const u8[:] = "BANDWIDTH";
const M3U8_ATTR_AVG_BANDWIDTH: const u8[:] = "AVERAGE-BANDWIDTH";
const M3U8_ATTR_CODECS:        const u8[:] = "CODECS";
const M3U8_ATTR_AUDIO:         const u8[:] = "AUDIO";
const M3U8_ATTR_URI:           const u8[:] = "URI";
const M3U8_ATTR_BYTERANGE:     const u8[:] = "BYTERANGE";

// Byte span [start, end) inside the original playlist buffer.
struct M3u8Span {
    start: i64 = 0,
    end:   i64 = 0,
}

// Discriminates between Master and Media playlists once observed.
enum M3u8PlaylistKind {
    Unknown,
    Master,
    Media,
}

// Parsed playlist-level header metadata updated as tags are scanned.
struct M3u8Header {
    kind:                M3u8PlaylistKind = M3u8PlaylistKind.Unknown,
    version:             u32              = 1,
    target_duration_sec: u32              = 0,
    media_sequence:      u64              = 0,
    end_list:            bool             = false,
    valid_magic:         bool             = false,
}

// Single media segment yielded from a Media playlist.
struct M3u8Segment {
    uri:               M3u8Span = M3u8Span { .. },
    title:             M3u8Span = M3u8Span { .. },
    program_date_time: M3u8Span = M3u8Span { .. },
    duration_ms:       u64      = 0,
    sequence:          u64      = 0,
    byte_range_len:    i64      = -1,
    byte_range_off:    i64      = -1,
    discontinuity:     bool     = false,
}

// Single variant stream yielded from a Master playlist.
struct M3u8Variant {
    uri:           M3u8Span = M3u8Span { .. },
    codecs:        M3u8Span = M3u8Span { .. },
    audio_group:   M3u8Span = M3u8Span { .. },
    bandwidth:     u64      = 0,
    avg_bandwidth: u64      = 0,
}

// Media initialization section yielded by `#EXT-X-MAP`.
struct M3u8InitMap {
    uri:            M3u8Span = M3u8Span { .. },
    byte_range_len: i64      = -1,
    byte_range_off: i64      = -1,
}

// Item emitted on each step of `M3u8Cursor.next`.
enum M3u8Item {
    Segment { seg: M3u8Segment },
    Variant { var_info: M3u8Variant },
    InitMap { map: M3u8InitMap },
    End,
    Error,
}

// Stateful zero-copy cursor over an HLS `.m3u8` byte slice.
struct M3u8Cursor {
    pos:                   i64         = 0,
    header:                M3u8Header  = M3u8Header { .. },
    pending_extinf:        bool        = false,
    pending_duration_ms:   u64         = 0,
    pending_title:         M3u8Span    = M3u8Span { .. },
    pending_pdt:           M3u8Span    = M3u8Span { .. },
    pending_discontinuity: bool        = false,
    pending_br_len:        i64         = -1,
    pending_br_off:        i64         = -1,
    last_br_end:           i64         = -1,
    next_seq:              u64         = 0,
    pending_stream_inf:    bool        = false,
    pending_var:           M3u8Variant = M3u8Variant { .. },
    started:               bool        = false,
}

// Safely clamps `sp` to `src` bounds and returns the zero-copy sub-slice.
// Example: `let uri = seg.uri.slice(playlist);`
inline fn slice(sp: M3u8Span, src: const u8[:]) -> const u8[:] {
    let n = src.len;
    let lo = clamp(sp.start, 0, n);
    let hi = clamp(sp.end, lo, n);
    return src[lo..hi];
}

// Returns true when `b` is horizontal ASCII whitespace (space or tab).
inline fn m3u8_is_ws(b: u8) -> bool {
    return b == M3U8_BYTE_SP || b == M3U8_BYTE_TAB;
}

// Compares two slices for exact byte equality without bounds checks.
checkfree fn m3u8_eq_bytes(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len {
        return false;
    }
    let n = a.len;
    assert(b.len == n);
    for i in 0..n {
        if a[i] != b[i] {
            return false;
        }
    }
    return true;
}

// Returns true when `line` starts with `prefix`.
checkfree fn m3u8_starts_with(line: const u8[:], prefix: const u8[:]) -> bool {
    let plen = prefix.len;
    if line.len < plen {
        return false;
    }
    for i in 0..plen {
        if line[i] != prefix[i] {
            return false;
        }
    }
    return true;
}

// Finds the first index of byte `needle` inside `s`, or -1 if absent.
checkfree fn m3u8_find_byte(s: const u8[:], needle: u8) -> i64 {
    for i in 0..s.len {
        if s[i] == needle {
            return i;
        }
    }
    return -1;
}

// Parses an unsigned base-10 integer with overflow checks.
checkfree fn m3u8_parse_u64(s: const u8[:]) -> u64, bool {
    let n = s.len;
    if n == 0 {
        return 0, false;
    }
    var acc: i64 = 0;
    for i in 0..(n - 1) {
        let ch = s[i];
        if ch < M3U8_BYTE_ZERO || ch > M3U8_BYTE_NINE {
            return 0, false;
        }
        let digit: i64 = ch - M3U8_BYTE_ZERO;
        if acc > M3U8_MAX_U64_DIV100_I64 || (acc == M3U8_MAX_U64_DIV100_I64 && digit > 1) {
            return 0, false;
        }
        acc = acc * 10 + digit;
    }
    let last = s[n - 1];
    if last < M3U8_BYTE_ZERO || last > M3U8_BYTE_NINE {
        return 0, false;
    }
    let last_d: u64 = last - M3U8_BYTE_ZERO;
    let acc_u:  u64 = acc as! u64;
    if acc_u == M3U8_MAX_U64_DIV10 && last_d > M3U8_MAX_U64_MOD10 {
        return 0, false;
    }
    return acc_u * 10 + last_d, true;
}

// Parses an unsigned base-10 integer that must fit in `u32`.
fn m3u8_parse_u32(s: const u8[:]) -> u32, bool {
    let v, ok = m3u8_parse_u64(s);
    if !ok || v > M3U8_MAX_U32 {
        return 0, false;
    }
    return v as! u32, true;
}

// Parses a non-negative base-10 integer that must fit in `i64`.
fn m3u8_parse_nonneg_i64(s: const u8[:]) -> i64, bool {
    let v, ok = m3u8_parse_u64(s);
    if !ok || v > M3U8_MAX_I64_U64 {
        return -1, false;
    }
    return v as! i64, true;
}

// Parses a decimal duration (e.g. `4.008`, `6.006`, `10`) into exact milliseconds.
// Example: `let ms, ok = m3u8_parse_duration_ms("4.008"); // ms == 4008, ok == true`
checkfree fn m3u8_parse_duration_ms(s: const u8[:]) -> u64, bool {
    if s.len == 0 {
        return 0, false;
    }
    var whole:       i64 = 0;
    var frac:        i64 = 0;
    var frac_digits: i64 = 0;
    var seen_dot = false;
    var seen_digit = false;

    for i in 0..s.len {
        let ch = s[i];
        if ch == M3U8_BYTE_DOT {
            if seen_dot {
                return 0, false;
            }
            seen_dot = true;
            continue;
        }
        if ch < M3U8_BYTE_ZERO || ch > M3U8_BYTE_NINE {
            return 0, false;
        }
        seen_digit = true;
        let digit: i64 = ch - M3U8_BYTE_ZERO;
        if !seen_dot {
            if whole > M3U8_MAX_DUR_DIV10_I64 || (whole == M3U8_MAX_DUR_DIV10_I64 && digit > 1) {
                return 0, false;
            }
            whole = whole * 10 + digit;
        } else if frac_digits < 3 {
            frac = frac * 10 + digit;
            frac_digits += 1;
        }
    }

    if !seen_digit {
        return 0, false;
    }
    while frac_digits < 3 {
        frac *= 10;
        frac_digits += 1;
    }
    let whole_u: u64 = whole as! u64;
    let frac_u:  u64 = frac as! u64;
    let max_whole = (M3U8_MAX_U64 - frac_u) / M3U8_MS_PER_SEC;
    if whole_u > max_whole {
        return 0, false;
    }
    return whole_u * M3U8_MS_PER_SEC + frac_u, true;
}

// Trims leading and trailing spaces/tabs from a span inside `src`.
fn m3u8_trim_span(src: const u8[:], sp: M3u8Span) -> M3u8Span {
    var s = clamp(sp.start, 0, src.len);
    var e = clamp(sp.end, s, src.len);
    while s < e && m3u8_is_ws(src[s]) {
        s += 1;
    }
    while e > s && m3u8_is_ws(src[e - 1]) {
        e -= 1;
    }
    return M3u8Span { start: s, end: e };
}

// Reads the next line starting at `pos`, stripping trailing `\r`, and advances `pos`.
// Returns `(line_span, true)` if a line was available, or `(empty, false)` at EOF.
fn m3u8_read_line(src: const u8[:], pos: i64&) -> M3u8Span, bool {
    let n = src.len;
    if pos < 0 || pos >= n {
        return M3u8Span { .. }, false;
    }
    let start = pos;
    let rel_lf = m3u8_find_byte(src[start..n], M3U8_BYTE_LF);
    var line_end = n;
    if rel_lf >= 0 {
        line_end = start + rel_lf;
        pos = line_end + 1;
    } else {
        pos = n;
    }
    if line_end > start && src[line_end - 1] == M3U8_BYTE_CR {
        line_end -= 1;
    }
    return M3u8Span { start: start, end: line_end }, true;
}

// Parses `<len>[@<offset>]` from a byte-range value slice.
fn m3u8_parse_byte_range(val: const u8[:]) -> i64, i64, bool {
    let at_idx = m3u8_find_byte(val, M3U8_BYTE_AT);
    if at_idx < 0 {
        let blen, ok = m3u8_parse_nonneg_i64(val);
        if !ok {
            return -1, -1, false;
        }
        return blen, -1, true;
    }
    let blen, ok_len = m3u8_parse_nonneg_i64(val[..at_idx]);
    let boff, ok_off = m3u8_parse_nonneg_i64(val[at_idx + 1..]);
    if !ok_len || !ok_off {
        return -1, -1, false;
    }
    return blen, boff, true;
}

// Scans a double-quoted attribute value starting at the opening quote (`idx` points to `"`).
fn m3u8_scan_quoted_val(src: const u8[:], idx: i64&, end: i64) -> M3u8Span, bool {
    idx += 1;
    let vstart = idx;
    while idx < end && src[idx] != M3U8_BYTE_QUOTE {
        idx += 1;
    }
    if idx >= end {
        return M3u8Span { .. }, false;
    }
    let vspan = M3u8Span { start: vstart, end: idx };
    idx += 1;
    while idx < end && m3u8_is_ws(src[idx]) {
        idx += 1;
    }
    if idx < end && src[idx] != M3U8_BYTE_COMMA {
        return M3u8Span { .. }, false;
    }
    if idx < end {
        idx += 1;
    }
    return vspan, true;
}

// Extracts one `KEY=VALUE` attribute pair from an HLS attribute list, honoring quotes.
// Advances `idx` past the attribute and optional trailing comma.
fn m3u8_next_attr(
    src:     const u8[:],
    idx:     i64&,
    end:     i64,
    key_out: M3u8Span&,
    val_out: M3u8Span&,
) -> bool, bool {
    let saved_idx = idx;
    var committed = false;
    defer if !committed {
        idx = saved_idx;
    }

    while idx < end && (m3u8_is_ws(src[idx]) || src[idx] == M3U8_BYTE_COMMA) {
        idx += 1;
    }
    if idx >= end {
        committed = true;
        return false, true;
    }

    let key_start = idx;
    while idx < end && src[idx] != M3U8_BYTE_EQ && src[idx] != M3U8_BYTE_COMMA {
        idx += 1;
    }
    if idx >= end || src[idx] != M3U8_BYTE_EQ {
        return false, false;
    }
    let kspan = m3u8_trim_span(src, M3u8Span { start: key_start, end: idx });
    if kspan.end <= kspan.start {
        return false, false;
    }
    idx += 1;

    var vspan = M3u8Span { .. };
    if idx < end && src[idx] == M3U8_BYTE_QUOTE {
        let qspan, qok = m3u8_scan_quoted_val(src, idx, end);
        if !qok {
            return false, false;
        }
        vspan = qspan;
    } else {
        let vstart = idx;
        while idx < end && src[idx] != M3U8_BYTE_COMMA {
            idx += 1;
        }
        vspan = m3u8_trim_span(src, M3u8Span { start: vstart, end: idx });
        if idx < end {
            idx += 1;
        }
    }

    key_out = kspan;
    val_out = vspan;
    committed = true;
    return true, true;
}

// Parses `#EXT-X-STREAM-INF:` attribute list into `out_var`.
fn m3u8_parse_stream_inf(src: const u8[:], attrs: M3u8Span, out_var: M3u8Variant&) -> bool {
    var parsed = M3u8Variant { .. };
    var has_bandwidth = false;
    var idx = attrs.start;
    var ksp = M3u8Span { .. };
    var vsp = M3u8Span { .. };

    loop {
        let has_more, ok = m3u8_next_attr(src, idx, attrs.end, ksp, vsp);
        if !ok {
            return false;
        }
        if !has_more {
            break;
        }
        let key = ksp.slice(src);
        let val = vsp.slice(src);
        if m3u8_eq_bytes(key, M3U8_ATTR_BANDWIDTH) {
            let bw, bw_ok = m3u8_parse_u64(val);
            if !bw_ok {
                return false;
            }
            parsed.bandwidth = bw;
            has_bandwidth = true;
        } else if m3u8_eq_bytes(key, M3U8_ATTR_AVG_BANDWIDTH) {
            let abw, abw_ok = m3u8_parse_u64(val);
            if !abw_ok {
                return false;
            }
            parsed.avg_bandwidth = abw;
        } else if m3u8_eq_bytes(key, M3U8_ATTR_CODECS) {
            parsed.codecs = vsp;
        } else if m3u8_eq_bytes(key, M3U8_ATTR_AUDIO) {
            parsed.audio_group = vsp;
        }
    }

    if !has_bandwidth {
        return false;
    }
    out_var = parsed;
    return true;
}

// Parses `#EXT-X-MAP:` attribute list into `out_map`.
fn m3u8_parse_init_map(src: const u8[:], attrs: M3u8Span, out_map: M3u8InitMap&) -> bool {
    var parsed = M3u8InitMap { .. };
    var has_uri = false;
    var idx = attrs.start;
    var ksp = M3u8Span { .. };
    var vsp = M3u8Span { .. };

    loop {
        let has_more, ok = m3u8_next_attr(src, idx, attrs.end, ksp, vsp);
        if !ok {
            return false;
        }
        if !has_more {
            break;
        }
        let key = ksp.slice(src);
        let val = vsp.slice(src);
        if m3u8_eq_bytes(key, M3U8_ATTR_URI) {
            if vsp.end <= vsp.start {
                return false;
            }
            parsed.uri = vsp;
            has_uri = true;
        } else if m3u8_eq_bytes(key, M3U8_ATTR_BYTERANGE) {
            let blen, boff, br_ok = m3u8_parse_byte_range(val);
            if !br_ok {
                return false;
            }
            parsed.byte_range_len = blen;
            parsed.byte_range_off = boff;
        }
    }

    if !has_uri {
        return false;
    }
    out_map = parsed;
    return true;
}

// Parses `#EXTINF:<duration>,[title]` and stores pending segment fields on `cur`.
fn m3u8_parse_extinf(cur: M3u8Cursor&, src: const u8[:], payload: M3u8Span) -> bool {
    let raw = payload.slice(src);
    let comma_idx = m3u8_find_byte(raw, M3U8_BYTE_COMMA);
    var dur_span = payload;
    var title_span = M3u8Span { .. };
    if comma_idx >= 0 {
        dur_span = M3u8Span { start: payload.start, end: payload.start + comma_idx };
        title_span = m3u8_trim_span(
            src,
            M3u8Span { start: payload.start + comma_idx + 1, end: payload.end },
        );
    }
    let clean_dur = m3u8_trim_span(src, dur_span).slice(src);
    let ms, ok = m3u8_parse_duration_ms(clean_dur);
    if !ok {
        return false;
    }
    cur.header.kind = M3u8PlaylistKind.Media;
    cur.pending_extinf = true;
    cur.pending_duration_ms = ms;
    cur.pending_title = title_span;
    return true;
}

// Clears per-segment pending attributes after emitting a segment.
fn m3u8_clear_pending_segment(cur: M3u8Cursor&) {
    cur.pending_extinf = false;
    cur.pending_duration_ms = 0;
    cur.pending_title = M3u8Span { .. };
    cur.pending_pdt = M3u8Span { .. };
    cur.pending_discontinuity = false;
    cur.pending_br_len = -1;
    cur.pending_br_off = -1;
}

// Updates playlist-level header tags (`VERSION`, `TARGETDURATION`, `MEDIA-SEQUENCE`, `ENDLIST`).
fn m3u8_apply_header_tag(cur: M3u8Cursor&, src: const u8[:], line: M3u8Span) -> bool, bool {
    let raw = line.slice(src);
    if m3u8_starts_with(raw, M3U8_TAG_VERSION) {
        let val = m3u8_trim_span(
            src,
            M3u8Span { start: line.start + M3U8_TAG_VERSION.len, end: line.end },
        ).slice(src);
        let ver, ok = m3u8_parse_u32(val);
        if !ok || ver == 0 {
            return true, false;
        }
        cur.header.version = ver;
        return true, true;
    }
    if m3u8_starts_with(raw, M3U8_TAG_TARGETDURATION) {
        let val = m3u8_trim_span(
            src,
            M3u8Span { start: line.start + M3U8_TAG_TARGETDURATION.len, end: line.end },
        ).slice(src);
        let td, ok = m3u8_parse_u32(val);
        if !ok {
            return true, false;
        }
        cur.header.kind = M3u8PlaylistKind.Media;
        cur.header.target_duration_sec = td;
        return true, true;
    }
    if m3u8_starts_with(raw, M3U8_TAG_MEDIA_SEQUENCE) {
        let val = m3u8_trim_span(
            src,
            M3u8Span { start: line.start + M3U8_TAG_MEDIA_SEQUENCE.len, end: line.end },
        ).slice(src);
        let seq, ok = m3u8_parse_u64(val);
        if !ok {
            return true, false;
        }
        cur.header.kind = M3u8PlaylistKind.Media;
        cur.header.media_sequence = seq;
        if !cur.started {
            cur.next_seq = seq;
        }
        return true, true;
    }
    if m3u8_eq_bytes(raw, M3U8_TAG_ENDLIST) {
        cur.header.kind = M3u8PlaylistKind.Media;
        cur.header.end_list = true;
        return true, true;
    }
    return false, true;
}

// Updates segment-scoped tags (`EXTINF`, `BYTERANGE`, `PROGRAM-DATE-TIME`, `DISCONTINUITY`).
// Returns `false` only when a recognized segment tag is malformed.
fn m3u8_apply_segment_tag(cur: M3u8Cursor&, src: const u8[:], line: M3u8Span) -> bool {
    let raw = line.slice(src);
    if m3u8_starts_with(raw, M3U8_TAG_EXTINF) {
        let payload = M3u8Span { start: line.start + M3U8_TAG_EXTINF.len, end: line.end };
        return m3u8_parse_extinf(cur, src, payload);
    }
    if m3u8_starts_with(raw, M3U8_TAG_BYTERANGE) {
        let val = m3u8_trim_span(
            src,
            M3u8Span { start: line.start + M3U8_TAG_BYTERANGE.len, end: line.end },
        ).slice(src);
        let blen, boff, ok = m3u8_parse_byte_range(val);
        if !ok {
            return false;
        }
        var resolved_off = boff;
        if resolved_off < 0 {
            if cur.last_br_end < 0 {
                return false;
            }
            resolved_off = cur.last_br_end;
        }
        if resolved_off > M3U8_MAX_I64 - blen {
            return false;
        }
        cur.header.kind = M3u8PlaylistKind.Media;
        cur.pending_br_len = blen;
        cur.pending_br_off = resolved_off;
        return true;
    }
    if m3u8_starts_with(raw, M3U8_TAG_PROGRAM_DATE_TIME) {
        cur.header.kind = M3u8PlaylistKind.Media;
        cur.pending_pdt = m3u8_trim_span(
            src,
            M3u8Span { start: line.start + M3U8_TAG_PROGRAM_DATE_TIME.len, end: line.end },
        );
        return true;
    }
    if m3u8_eq_bytes(raw, M3U8_TAG_DISCONTINUITY) {
        cur.header.kind = M3u8PlaylistKind.Media;
        cur.pending_discontinuity = true;
        return true;
    }
    return true;
}

// Opens an HLS `.m3u8` playlist, stripping an optional UTF-8 BOM and validating `#EXTM3U`.
// Example:
// ```goose
// let cur, ok = kometa::m3u8_open(src);
// guard ok else { return; }
// ```
fn m3u8_open(src: const u8[:]) -> M3u8Cursor, bool {
    var pos: i64 = 0;
    if src.len >= M3U8_BOM_LEN && src[0] == M3U8_BOM_0 && src[1] == M3U8_BOM_1 && src[2] == M3U8_BOM_2 {
        pos = M3U8_BOM_LEN;
    }

    var line = M3u8Span { .. };
    var found_magic = false;
    loop {
        let sp, ok = m3u8_read_line(src, pos);
        if !ok {
            break;
        }
        let trimmed = m3u8_trim_span(src, sp);
        if trimmed.end == trimmed.start {
            continue;
        }
        line = trimmed;
        found_magic = true;
        break;
    }

    if !found_magic || !m3u8_eq_bytes(line.slice(src), M3U8_TAG_EXTM3U) {
        return M3u8Cursor { .. }, false;
    }

    var cur = M3u8Cursor { pos: pos, .. };
    cur.header.valid_magic = true;
    return cur, true;
}

// Builds and clears a pending segment item for the given URI line.
fn m3u8_emit_segment(cur: M3u8Cursor&, uri: M3u8Span) -> M3u8Item {
    let seg = M3u8Segment {
        uri:               uri,
        title:             cur.pending_title,
        program_date_time: cur.pending_pdt,
        duration_ms:       cur.pending_duration_ms,
        sequence:          cur.next_seq,
        byte_range_len:    cur.pending_br_len,
        byte_range_off:    cur.pending_br_off,
        discontinuity:     cur.pending_discontinuity,
    };
    if cur.pending_br_len >= 0 && cur.pending_br_off >= 0 {
        cur.last_br_end = cur.pending_br_off + cur.pending_br_len;
    }
    cur.next_seq += 1;
    cur.started = true;
    m3u8_clear_pending_segment(cur);
    return M3u8Item.Segment { seg: seg };
}

// Internal outcome of processing a single `#`-prefixed line.
enum M3u8TagStep {
    Continue,
    EmitMap { map: M3u8InitMap },
    Error,
}

// Processes a `#`-prefixed tag or comment line against `cur`.
fn m3u8_handle_tag(cur: M3u8Cursor&, src: const u8[:], line: M3u8Span) -> M3u8TagStep {
    let text = line.slice(src);
    if m3u8_starts_with(text, M3U8_TAG_MAP) {
        var init_map = M3u8InitMap { .. };
        let attrs = M3u8Span { start: line.start + M3U8_TAG_MAP.len, end: line.end };
        if !m3u8_parse_init_map(src, attrs, init_map) {
            return M3u8TagStep.Error;
        }
        cur.header.kind = M3u8PlaylistKind.Media;
        return M3u8TagStep.EmitMap { map: init_map };
    }
    if m3u8_starts_with(text, M3U8_TAG_STREAM_INF) {
        var var_info = M3u8Variant { .. };
        let attrs = M3u8Span { start: line.start + M3U8_TAG_STREAM_INF.len, end: line.end };
        if !m3u8_parse_stream_inf(src, attrs, var_info) {
            return M3u8TagStep.Error;
        }
        cur.header.kind = M3u8PlaylistKind.Master;
        cur.pending_stream_inf = true;
        cur.pending_var = var_info;
        return M3u8TagStep.Continue;
    }

    let h_matched, h_ok = m3u8_apply_header_tag(cur, src, line);
    if !h_ok {
        return M3u8TagStep.Error;
    }
    if h_matched {
        return M3u8TagStep.Continue;
    }

    if !m3u8_apply_segment_tag(cur, src, line) {
        return M3u8TagStep.Error;
    }
    return M3u8TagStep.Continue;
}

// Advances `cur` through `src` until the next `Segment`, `Variant`, `InitMap`, `End`, or `Error`.
// On `M3u8Item.Error`, `cur` is rolled back to its pre-call state.
//
// Example:
//   var cur, ok = kometa::m3u8_open(src);
//   loop {
//       match cur.next(src) {
//           Segment s => { ... },
//           End => { break; },
//           Error => { break; },
//           _ => {},
//       }
//   }
fn next(cur: M3u8Cursor&, src: const u8[:]) -> M3u8Item {
    let saved = cur;
    var committed = false;
    defer if !committed {
        cur = saved;
    }

    if !cur.header.valid_magic {
        return M3u8Item.Error;
    }

    loop {
        let raw_line, ok = m3u8_read_line(src, cur.pos);
        if !ok {
            if cur.pending_extinf || cur.pending_stream_inf {
                return M3u8Item.Error;
            }
            committed = true;
            return M3u8Item.End;
        }
        let line = m3u8_trim_span(src, raw_line);
        if line.end == line.start {
            continue;
        }

        if src[line.start] == M3U8_BYTE_HASH {
            match m3u8_handle_tag(cur, src, line) {
                Continue => { continue; },
                EmitMap m => {
                    committed = true;
                    return M3u8Item.InitMap { map: m.map };
                },
                Error => { return M3u8Item.Error; },
            }
        }

        if cur.pending_extinf {
            let item = m3u8_emit_segment(cur, line);
            committed = true;
            return item;
        }
        if cur.pending_stream_inf {
            var v = cur.pending_var;
            v.uri = line;
            cur.pending_stream_inf = false;
            cur.pending_var = M3u8Variant { .. };
            cur.started = true;
            committed = true;
            return M3u8Item.Variant { var_info: v };
        }
    }
}
