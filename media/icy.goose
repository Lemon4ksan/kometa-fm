// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation ICY (SHOUTcast/Icecast) metadata streaming demuxer
// and RFC-style key-value span parser.
namespace kometa;

import std;

// ICY metadata length byte is multiplied by 16 to yield the padded block size.
const ICY_META_BLOCK_MULTIPLIER: i64 = 16;

// Maximum padded ICY metadata payload size in bytes (255 * 16).
const ICY_MAX_META_LEN: i64 = 4080;

// Conventional Icecast/SHOUTcast default metadata interval in audio bytes.
const ICY_DEFAULT_METAINT: i64 = 16000;

const ICY_META_PAD_BYTE:    u8 = 0;
const ICY_DELIM_QUOTE:      u8 = '\'';
const ICY_DELIM_SEMI:       u8 = ';';
const ICY_DELIM_EQ:         u8 = '=';
const ICY_ASCII_UPPER_A:    u8 = 'A';
const ICY_ASCII_UPPER_Z:    u8 = 'Z';
const ICY_ASCII_CASE_DELTA: u8 = 32;

const ICY_KEY_STREAM_TITLE: const u8[:] = "streamtitle";
const ICY_KEY_STREAM_URL:   const u8[:] = "streamurl";

// Current phase of the flat ICY demuxer state machine.
enum IcyState {
    Audio,
    MetaLen,
    MetaBody,
    Error,
}

// Zero-allocation ICY stream demuxer with inline 4080-byte metadata accumulator.
struct IcyDemuxer {
    metaint:         i64        = 0,
    audio_remaining: i64        = 0,
    meta_remaining:  i64        = 0,
    state:           IcyState   = IcyState.Audio,
    meta_buf:        u8[..4080] = [],
}

// Event emitted by a single call to `icy_step`.
// `Audio { start, end }` references a zero-copy range `input[start..end]`.
enum IcyStepEvent {
    Audio { start: i64, end: i64 },
    Metadata,
    EmptyMetadata,
    NeedMore,
    Error,
}

// Zero-copy byte spans into a raw ICY metadata payload for `StreamTitle` and `StreamUrl`.
struct IcyMetaSpans {
    title_start: i64  = 0,
    title_end:   i64  = 0,
    url_start:   i64  = 0,
    url_end:     i64  = 0,
    has_title:   bool = false,
    has_url:     bool = false,
}

// Initializes an ICY demuxer for the given `icy-metaint` byte interval.
// Rejects negative intervals; `metaint == 0` enables pure audio passthrough.
//
// Example:
//     var d, ok = kometa::icy_init(16000);
//     assert(ok);
fn icy_init(metaint: i64) -> IcyDemuxer, bool {
    guard metaint >= 0 else {
        return IcyDemuxer {
            metaint:         0,
            audio_remaining: 0,
            meta_remaining:  0,
            state:           IcyState.Error,
            meta_buf:        [],
        }, false;
    }
    return IcyDemuxer {
        metaint:         metaint,
        audio_remaining: metaint,
        meta_remaining:  0,
        state:           IcyState.Audio,
        meta_buf:        [],
    }, true;
}

// Resets an existing ICY demuxer in place to a new `metaint` interval.
// Returns `false` without mutating `d` if `metaint < 0`.
//
// Example:
//     assert(kometa::icy_reset(d, 8192));
fn icy_reset(d: IcyDemuxer&, metaint: i64) -> bool {
    guard metaint >= 0 else {
        return false;
    }
    d.metaint = metaint;
    d.audio_remaining = metaint;
    d.meta_remaining = 0;
    d.state = IcyState.Audio;
    d.meta_buf.clear();
    return true;
}

// Advances the demuxer by one step over `input`, returning `(consumed, event)`.
//
// Audio bytes are never copied: `IcyStepEvent.Audio { start, end }` yields the
// exact slice indices into `input`. When `IcyStepEvent.Metadata` is returned,
// read the trimmed payload via `icy_meta_bytes(d)`.
//
// Example:
//     let n, ev = kometa::icy_step(d, chunk);
//     match ev {
//         Audio a => { let pcm_or_mp3 = chunk[a.start..a.end]; },
//         Metadata => { let raw = kometa::icy_meta_bytes(d); },
//         EmptyMetadata => {},
//         NeedMore => {},
//         Error => {},
//     }
fn icy_step(d: IcyDemuxer&, input: const u8[:]) -> i64, IcyStepEvent {
    if d.state == IcyState.Error {
        return 0, IcyStepEvent.Error;
    }
    guard d.metaint >= 0 else {
        d.state = IcyState.Error;
        return 0, IcyStepEvent.Error;
    }
    if input.len == 0 {
        return 0, IcyStepEvent.NeedMore;
    }
    match d.state {
        Audio => {
            return icy_step_audio(d, input);
        },
        MetaLen => {
            return icy_step_meta_len(d, input);
        },
        MetaBody => {
            return icy_step_meta_body(d, input);
        },
        Error => {
            return 0, IcyStepEvent.Error;
        },
    }
}

fn icy_step_audio(d: IcyDemuxer&, input: const u8[:]) -> i64, IcyStepEvent {
    if d.metaint == 0 {
        return input.len, IcyStepEvent.Audio { start: 0, end: input.len };
    }
    guard d.audio_remaining > 0 else {
        d.state = IcyState.Error;
        return 0, IcyStepEvent.Error;
    }
    let take = min(input.len, d.audio_remaining);
    d.audio_remaining -= take;
    if d.audio_remaining == 0 {
        d.state = IcyState.MetaLen;
    }
    return take, IcyStepEvent.Audio { start: 0, end: take };
}

fn icy_step_meta_len(d: IcyDemuxer&, input: const u8[:]) -> i64, IcyStepEvent {
    guard input.len > 0 else {
        return 0, IcyStepEvent.NeedMore;
    }
    let blocks: i64 = input[0];
    let meta_len = blocks * ICY_META_BLOCK_MULTIPLIER;
    d.meta_buf.clear();
    if meta_len == 0 {
        d.meta_remaining = 0;
        d.audio_remaining = d.metaint;
        d.state = IcyState.Audio;
        return 1, IcyStepEvent.EmptyMetadata;
    }
    d.meta_remaining = meta_len;
    d.state = IcyState.MetaBody;
    if input.len == 1 {
        return 1, IcyStepEvent.NeedMore;
    }
    let body_consumed, body_ev = icy_step_meta_body(d, input[1..]);
    if body_ev == IcyStepEvent.Error {
        return 0, IcyStepEvent.Error;
    }
    return 1 + body_consumed, body_ev;
}

fn icy_step_meta_body(d: IcyDemuxer&, input: const u8[:]) -> i64, IcyStepEvent {
    var committed = false;
    let saved_len = d.meta_buf.len;
    defer if !committed {
        d.meta_buf.resize(saved_len);
    }
    guard d.meta_remaining > 0 && d.meta_remaining <= ICY_MAX_META_LEN else {
        d.state = IcyState.Error;
        return 0, IcyStepEvent.Error;
    }
    let take = min(input.len, d.meta_remaining);
    guard take <= d.meta_buf.cap - d.meta_buf.len else {
        d.state = IcyState.Error;
        return 0, IcyStepEvent.Error;
    }
    if take > 0 {
        d.meta_buf.append(input[..take]);
        d.meta_remaining -= take;
    }
    committed = true;
    if d.meta_remaining == 0 {
        d.audio_remaining = d.metaint;
        d.state = IcyState.Audio;
        return take, IcyStepEvent.Metadata;
    }
    return take, IcyStepEvent.NeedMore;
}

// Returns the length of `buf` excluding trailing `0x00` padding bytes.
checkfree fn icy_trimmed_len(buf: const u8[:]) -> i64 {
    var trimmed = 0;
    for i in 0..buf.len {
        if buf[i] != ICY_META_PAD_BYTE {
            trimmed = i + 1;
        }
    }
    return trimmed;
}

// Returns a zero-copy view of the latest completed ICY metadata payload with
// trailing `0x00` padding bytes stripped.
//
// Example:
//     let raw = kometa::icy_meta_bytes(d);
//     let spans = kometa::icy_parse_metadata(raw);
fn icy_meta_bytes(d: const IcyDemuxer&) -> const u8[:] {
    let trimmed = icy_trimmed_len(d.meta_buf);
    return d.meta_buf[..trimmed];
}

inline fn icy_ascii_lower(b: u8) -> u8 {
    if b >= ICY_ASCII_UPPER_A && b <= ICY_ASCII_UPPER_Z {
        return b + ICY_ASCII_CASE_DELTA;
    }
    return b;
}

inline fn icy_is_sep_or_space(b: u8) -> bool {
    return b == ICY_DELIM_SEMI || b == ' ' || b == '\t' || b == '\r' || b == '\n';
}

checkfree fn icy_eq_lower(a: const u8[:], lower_b: const u8[:]) -> bool {
    let n = a.len;
    guard lower_b.len == n else {
        return false;
    }
    for i in 0..n {
        if icy_ascii_lower(a[i]) != lower_b[i] {
            return false;
        }
    }
    return true;
}

checkfree fn icy_skip_seps(buf: const u8[:], start: i64) -> i64 {
    guard start >= 0 && start <= buf.len else {
        return buf.len;
    }
    for i in start..buf.len {
        if !icy_is_sep_or_space(buf[i]) {
            return i;
        }
    }
    return buf.len;
}

checkfree fn icy_scan_key_delim(buf: const u8[:], start: i64) -> i64 {
    guard start >= 0 && start <= buf.len else {
        return buf.len;
    }
    for i in start..buf.len {
        if buf[i] == ICY_DELIM_EQ || buf[i] == ICY_DELIM_SEMI {
            return i;
        }
    }
    return buf.len;
}

checkfree fn icy_trim_end_spaces(buf: const u8[:]) -> i64 {
    var trimmed = 0;
    for i in 0..buf.len {
        let b = buf[i];
        if b != ' ' && b != '\t' && b != '\r' && b != '\n' {
            trimmed = i + 1;
        }
    }
    return trimmed;
}

checkfree fn icy_find_byte_from(buf: const u8[:], start: i64, target: u8) -> i64 {
    guard start >= 0 && start <= buf.len else {
        return -1;
    }
    for i in start..buf.len {
        if buf[i] == target {
            return i;
        }
    }
    return -1;
}

// Finds the closing quote of a SHOUTcast field value starting at `start`.
// Terminates only at `';` or a trailing `'` at end-of-payload so interior
// apostrophes (e.g. `Don't Stop Me Now`) remain intact.
checkfree fn icy_find_quoted_end(buf: const u8[:], start: i64) -> i64, i64 {
    guard start >= 0 && start <= buf.len else {
        return buf.len, buf.len;
    }
    for i in start..buf.len {
        if buf[i] == ICY_DELIM_QUOTE {
            let next = i + 1;
            if next == buf.len {
                return i, buf.len;
            }
            if next >= 0 && next < buf.len && buf[next] == ICY_DELIM_SEMI {
                return i, next + 1;
            }
        }
    }
    return buf.len, buf.len;
}

fn icy_parse_value(trimmed: const u8[:], val_pos: i64) -> i64, i64, i64 {
    let n = trimmed.len;
    if val_pos < n && trimmed[val_pos] == ICY_DELIM_QUOTE {
        let val_start = val_pos + 1;
        let val_end, next_pos = icy_find_quoted_end(trimmed, val_start);
        return val_start, val_end, next_pos;
    }
    let semi = icy_find_byte_from(trimmed, val_pos, ICY_DELIM_SEMI);
    if semi >= 0 {
        return val_pos, semi, semi + 1;
    }
    return val_pos, n, n;
}

fn icy_record_span(spans: IcyMetaSpans&, key: const u8[:], val_start: i64, val_end: i64) {
    if icy_eq_lower(key, ICY_KEY_STREAM_TITLE) {
        spans.title_start = val_start;
        spans.title_end = val_end;
        spans.has_title = true;
    } else if icy_eq_lower(key, ICY_KEY_STREAM_URL) {
        spans.url_start = val_start;
        spans.url_end = val_end;
        spans.has_url = true;
    }
}

// Parses SHOUTcast ICY metadata key-value pairs into zero-copy byte spans.
//
// Recognizes `StreamTitle` and `StreamUrl` case-insensitively, strips trailing
// `0x00` padding, and terminates quoted values at `';` (or a trailing `'` at
// end of payload) so apostrophes inside titles are preserved intact.
//
// Example:
//     let raw = "StreamTitle='Guns N' Roses - Don't Cry';StreamUrl='https://stvol.fm';";
//     let spans = kometa::icy_parse_metadata(raw);
//     assert(spans.has_title && spans.has_url);
//     assert(raw[spans.title_start..spans.title_end] == "Guns N' Roses - Don't Cry");
fn icy_parse_metadata(raw: const u8[:]) -> IcyMetaSpans {
    var spans = IcyMetaSpans { .. };
    let n = icy_trimmed_len(raw);
    let trimmed = raw[..n];
    var pos: i64 = 0;

    while pos < n {
        pos = icy_skip_seps(trimmed, pos);
        if pos >= n {
            break;
        }
        let key_start = pos;
        let delim = icy_scan_key_delim(trimmed, pos);
        if delim >= n || trimmed[delim] != ICY_DELIM_EQ {
            pos = if delim < n { delim + 1 } else { n };
            continue;
        }
        let key_raw = trimmed[key_start..delim];
        let key_clean = key_raw[..icy_trim_end_spaces(key_raw)];
        let val_start, val_end, next_pos = icy_parse_value(trimmed, delim + 1);
        icy_record_span(spans, key_clean, val_start, val_end);
        pos = next_pos;
    }

    return spans;
}

// Returns the zero-copy `StreamTitle` byte slice from `raw`, or an empty slice
// if absent or out of bounds.
//
// Example:
//     let spans = kometa::icy_parse_metadata(raw);
//     let title = kometa::icy_title_slice(raw, spans);
fn icy_title_slice(raw: const u8[:], spans: IcyMetaSpans) -> const u8[:] {
    guard spans.has_title else {
        return raw[..0];
    }
    guard spans.title_start >= 0 && spans.title_end >= spans.title_start && spans.title_end <= raw.len else {
        return raw[..0];
    }
    return raw[spans.title_start..spans.title_end];
}

// Returns the zero-copy `StreamUrl` byte slice from `raw`, or an empty slice
// if absent or out of bounds.
//
// Example:
//     let spans = kometa::icy_parse_metadata(raw);
//     let url = kometa::icy_url_slice(raw, spans);
fn icy_url_slice(raw: const u8[:], spans: IcyMetaSpans) -> const u8[:] {
    guard spans.has_url else {
        return raw[..0];
    }
    guard spans.url_start >= 0 && spans.url_end >= spans.url_start && spans.url_end <= raw.len else {
        return raw[..0];
    }
    return raw[spans.url_start..spans.url_end];
}
