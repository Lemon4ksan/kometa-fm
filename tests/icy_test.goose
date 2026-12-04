// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: icy tests ok
import std;
import kometa from "..";

struct MetaItem {
    bytes: u8[..128] = [],
}

fn append_meta_block(wire: u8[>..]&, payload: const u8[:]) {
    if payload.len == 0 {
        wire.push(0);
        return;
    }
    let blocks = (payload.len + kometa::ICY_META_BLOCK_MULTIPLIER - 1) / kometa::ICY_META_BLOCK_MULTIPLIER;
    assert(blocks >= 1 && blocks <= 255);
    wire.push(blocks as u8);
    wire.append(payload);
    let total = blocks * kometa::ICY_META_BLOCK_MULTIPLIER;
    let pad_len = total - payload.len;
    for i in 0..pad_len {
        wire.push(0);
    }
}

fn test_init_and_passthrough() {
    assert(kometa::ICY_META_BLOCK_MULTIPLIER == 16);
    assert(kometa::ICY_MAX_META_LEN == 4080);
    assert(kometa::ICY_DEFAULT_METAINT == 16000);

    // Reject negative metaint values.
    var bad1, ok1 = kometa::icy_init(-1);
    assert(!ok1);
    assert(bad1.state == kometa::IcyState.Error);
    let c_bad, ev_bad = kometa::icy_step(bad1, "audio");
    assert(c_bad == 0);
    assert(ev_bad == kometa::IcyStepEvent.Error);

    var bad2, ok2 = kometa::icy_init(-16000);
    assert(!ok2);
    assert(bad2.state == kometa::IcyState.Error);

    // metaint == 0 is pure audio passthrough with zero ICY framing.
    var pass, ok_pass = kometa::icy_init(0);
    assert(ok_pass);
    assert(pass.metaint == 0);
    assert(pass.state == kometa::IcyState.Audio);

    let c_empty, ev_empty = kometa::icy_step(pass, "");
    assert(c_empty == 0);
    assert(ev_empty == kometa::IcyStepEvent.NeedMore);

    var raw: u8[>..] = [];
    raw.append("RAW_AUDIO_");
    raw.push(0);
    raw.push(255);
    raw.append("_TAIL");

    let c1, ev1 = kometa::icy_step(pass, raw);
    assert(c1 == raw.len);
    match ev1 {
        Audio a => {
            assert(a.start == 0);
            assert(a.end == raw.len);
            assert(raw[a.start..a.end] == raw);
        },
        _ => {
            assert(false);
        },
    }
    assert(pass.state == kometa::IcyState.Audio);
    assert(kometa::icy_meta_bytes(pass).len == 0);
}

fn run_chunked_standard_stream(wire: const u8[:], chunk_size: i64) {
    var d, ok = kometa::icy_init(8);
    assert(ok);

    var audio_out:   u8[..64]      = [];
    var metas:       MetaItem[..4] = [];
    var empty_count: i64           = 0;

    var offset: i64 = 0;
    while offset < wire.len {
        let end = min(offset + chunk_size, wire.len);
        let chunk = wire[offset..end];
        var pos: i64 = 0;
        while pos < chunk.len {
            let sub = chunk[pos..];
            let consumed, ev = kometa::icy_step(d, sub);
            match ev {
                Audio a => {
                    assert(consumed > 0);
                    assert(a.start == 0 && a.end == consumed);
                    audio_out.append(sub[a.start..a.end]);
                    pos += consumed;
                },
                Metadata => {
                    assert(consumed > 0);
                    let meta_slice = kometa::icy_meta_bytes(d);
                    assert(meta_slice.len <= 128);
                    var item = MetaItem { .. };
                    item.bytes.append(meta_slice);
                    metas.push(item);
                    pos += consumed;
                },
                EmptyMetadata => {
                    assert(consumed == 1);
                    assert(kometa::icy_meta_bytes(d).len == 0);
                    empty_count += 1;
                    pos += consumed;
                },
                NeedMore => {
                    assert(consumed == sub.len);
                    pos += consumed;
                    break;
                },
                Error => {
                    assert(false);
                },
            }
        }
        offset = end;
    }

    assert(audio_out == "ABCDEFGHIJKLMNOPQRSTUVWXYZ01");
    assert(empty_count == 1);
    assert(metas.len == 2);
    assert(metas[0].bytes == "StreamTitle='A - B';");
    assert(metas[1].bytes == "StreamTitle='Guns N' Roses - Don't Cry';StreamUrl='https://stvol.fm';");

    let s0 = kometa::icy_parse_metadata(metas[0].bytes);
    assert(s0.has_title && !s0.has_url);
    assert(kometa::icy_title_slice(metas[0].bytes, s0) == "A - B");
    assert(kometa::icy_url_slice(metas[0].bytes, s0) == "");

    let s1 = kometa::icy_parse_metadata(metas[1].bytes);
    assert(s1.has_title && s1.has_url);
    assert(kometa::icy_title_slice(metas[1].bytes, s1) == "Guns N' Roses - Don't Cry");
    assert(kometa::icy_url_slice(metas[1].bytes, s1) == "https://stvol.fm");
}

fn test_standard_metaint8_and_chunk_splits() {
    var wire: u8[>..] = [];
    // Audio block 1 (8 bytes) + empty metadata (length_byte = 0).
    wire.append("ABCDEFGH");
    append_meta_block(wire, "");

    // Audio block 2 (8 bytes) + 32-byte padded metadata (length_byte = 2).
    wire.append("IJKLMNOP");
    append_meta_block(wire, "StreamTitle='A - B';");

    // Audio block 3 (8 bytes) + 80-byte padded metadata with apostrophes (length_byte = 5).
    wire.append("QRSTUVWX");
    append_meta_block(wire, "StreamTitle='Guns N' Roses - Don't Cry';StreamUrl='https://stvol.fm';");

    // Trailing partial audio block (4 bytes).
    wire.append("YZ01");

    // Full-buffer, 1-byte-at-a-time, and irregular splits must match identically.
    run_chunked_standard_stream(wire, wire.len);
    run_chunked_standard_stream(wire, 1);
    run_chunked_standard_stream(wire, 2);
    run_chunked_standard_stream(wire, 3);
    run_chunked_standard_stream(wire, 7);
    run_chunked_standard_stream(wire, 13);
}

fn run_max_meta_chunked(wire: const u8[:], chunk_size: i64) {
    var d, ok = kometa::icy_init(4);
    assert(ok);

    var audio_out:  u8[>..]    = [];
    var meta_out:   u8[..4080] = [];
    var meta_count: i64        = 0;

    var offset: i64 = 0;
    while offset < wire.len {
        let end = min(offset + chunk_size, wire.len);
        let chunk = wire[offset..end];
        var pos: i64 = 0;
        while pos < chunk.len {
            let sub = chunk[pos..];
            let consumed, ev = kometa::icy_step(d, sub);
            match ev {
                Audio a => {
                    audio_out.append(sub[a.start..a.end]);
                    pos += consumed;
                },
                Metadata => {
                    let meta = kometa::icy_meta_bytes(d);
                    meta_out.clear();
                    assert(meta.len <= meta_out.cap);
                    meta_out.append(meta);
                    meta_count += 1;
                    pos += consumed;
                },
                EmptyMetadata => {
                    assert(false);
                },
                NeedMore => {
                    assert(consumed == sub.len);
                    pos += consumed;
                    break;
                },
                Error => {
                    assert(false);
                },
            }
        }
        offset = end;
    }

    assert(audio_out == "MAX!DONE");
    assert(meta_count == 1);
    assert(meta_out.len == 4075);

    let spans = kometa::icy_parse_metadata(meta_out);
    assert(spans.has_title && !spans.has_url);
    let title = kometa::icy_title_slice(meta_out, spans);
    assert(title.len == 4060);
    assert(title[0] == 'x');
    assert(title[4059] == 'x');
}

fn test_max_metadata_block_4080() {
    var wire: u8[>..] = [];
    wire.append("MAX!");
    wire.push(255);
    wire.append("StreamTitle='");
    for i in 0..4060 {
        wire.push('x');
    }
    wire.append("';");
    for i in 0..5 {
        wire.push(0);
    }
    wire.append("DONE");

    // 4 audio + 1 len + 4080 meta + 4 audio = 4089 bytes.
    assert(wire.len == 4089);

    run_max_meta_chunked(wire, wire.len);
    run_max_meta_chunked(wire, 17);
    run_max_meta_chunked(wire, 1);

    // Non-zero length byte with all-NUL metadata body trims to empty slice.
    var nul_wire: u8[>..] = [];
    nul_wire.append("1234");
    nul_wire.push(1);
    for i in 0..16 {
        nul_wire.push(0);
    }
    var d, ok = kometa::icy_init(4);
    assert(ok);
    let c1, ev1 = kometa::icy_step(d, nul_wire);
    assert(c1 == 4);
    match ev1 {
        Audio a => {
            assert(a.start == 0 && a.end == 4);
        },
        _ => {
            assert(false);
        },
    }
    let c2, ev2 = kometa::icy_step(d, nul_wire[4..]);
    assert(c2 == 17);
    assert(ev2 == kometa::IcyStepEvent.Metadata);
    let raw_nul = kometa::icy_meta_bytes(d);
    assert(raw_nul.len == 0);
    let spans_nul = kometa::icy_parse_metadata(raw_nul);
    assert(!spans_nul.has_title && !spans_nul.has_url);
}

fn test_parse_metadata_cases() {
    // Interior apostrophes preserved with `';` delimiter.
    let m1 = "StreamTitle='Guns N' Roses - Don't Cry';StreamUrl='https://stvol.fm';";
    let s1 = kometa::icy_parse_metadata(m1);
    assert(s1.has_title && s1.has_url);
    assert(m1[s1.title_start..s1.title_end] == "Guns N' Roses - Don't Cry");
    assert(m1[s1.url_start..s1.url_end] == "https://stvol.fm");

    // Title ending in an apostrophe (`'';`).
    let m2 = "StreamTitle='Rockin'';StreamUrl='https://example.org';";
    let s2 = kometa::icy_parse_metadata(m2);
    assert(s2.has_title && s2.has_url);
    assert(kometa::icy_title_slice(m2, s2) == "Rockin'");
    assert(kometa::icy_url_slice(m2, s2) == "https://example.org");

    // Missing StreamUrl.
    let m3 = "StreamTitle='Solo Artist - Track';";
    let s3 = kometa::icy_parse_metadata(m3);
    assert(s3.has_title && !s3.has_url);
    assert(kometa::icy_title_slice(m3, s3) == "Solo Artist - Track");
    assert(kometa::icy_url_slice(m3, s3) == "");

    // Empty StreamTitle='' followed by StreamUrl.
    let m4 = "StreamTitle='';StreamUrl='https://stvol.fm';";
    let s4 = kometa::icy_parse_metadata(m4);
    assert(s4.has_title && s4.has_url);
    assert(kometa::icy_title_slice(m4, s4) == "");
    assert(kometa::icy_url_slice(m4, s4) == "https://stvol.fm");

    // Empty StreamTitle='' at end of metadata without trailing semicolon.
    let m5 = "StreamTitle=''";
    let s5 = kometa::icy_parse_metadata(m5);
    assert(s5.has_title && !s5.has_url);
    assert(kometa::icy_title_slice(m5, s5) == "");

    // Case-insensitive keys (`streamtitle=`, `STREAMURL=`, mixed case).
    let m6 = "streamtitle='Lower Key';STREAMURL='https://upper.example';";
    let s6 = kometa::icy_parse_metadata(m6);
    assert(s6.has_title && s6.has_url);
    assert(kometa::icy_title_slice(m6, s6) == "Lower Key");
    assert(kometa::icy_url_slice(m6, s6) == "https://upper.example");

    let m7 = "sTrEaMtItLe='Mixed Case'";
    let s7 = kometa::icy_parse_metadata(m7);
    assert(s7.has_title && !s7.has_url);
    assert(kometa::icy_title_slice(m7, s7) == "Mixed Case");

    // Unknown keys, leading/extra semicolons, and spaces.
    let m8 = "; StreamGenre='Ambient'; StreamTitle='After Unknown'; adw_ad='1'; StreamUrl='https://radio.example';";
    let s8 = kometa::icy_parse_metadata(m8);
    assert(s8.has_title && s8.has_url);
    assert(kometa::icy_title_slice(m8, s8) == "After Unknown");
    assert(kometa::icy_url_slice(m8, s8) == "https://radio.example");

    // Direct NUL-padded input.
    let m9 = "StreamTitle='Padded';\0\0\0\0";
    let s9 = kometa::icy_parse_metadata(m9);
    assert(s9.has_title && !s9.has_url);
    assert(kometa::icy_title_slice(m9, s9) == "Padded");

    // Empty and malformed inputs.
    let s_empty = kometa::icy_parse_metadata("");
    assert(!s_empty.has_title && !s_empty.has_url);

    let m_mal = "broken;StreamTitle='Recovered';trailing_no_eq";
    let s_mal = kometa::icy_parse_metadata(m_mal);
    assert(s_mal.has_title && !s_mal.has_url);
    assert(kometa::icy_title_slice(m_mal, s_mal) == "Recovered");
}

fn test_reset_and_error_guards() {
    var d, ok = kometa::icy_init(4);
    assert(ok);
    let c1, ev1 = kometa::icy_step(d, "1234");
    assert(c1 == 4);
    match ev1 {
        Audio a => {
            assert(a.start == 0 && a.end == 4);
        },
        _ => {
            assert(false);
        },
    }
    assert(d.state == kometa::IcyState.MetaLen);

    // Invalid reset preserves existing state.
    assert(!kometa::icy_reset(d, -10));
    assert(d.metaint == 4);
    assert(d.state == kometa::IcyState.MetaLen);

    // Valid reset returns to fresh Audio state.
    assert(kometa::icy_reset(d, 6));
    assert(d.metaint == 6);
    assert(d.audio_remaining == 6);
    assert(d.state == kometa::IcyState.Audio);
    assert(kometa::icy_meta_bytes(d).len == 0);

    // Corrupted meta_remaining transitions demuxer to Error safely.
    d.state = kometa::IcyState.MetaBody;
    d.meta_remaining = 9999;
    let c_err, ev_err = kometa::icy_step(d, "abcd");
    assert(c_err == 0);
    assert(ev_err == kometa::IcyStepEvent.Error);
    assert(d.state == kometa::IcyState.Error);
}

fn main() {
    test_init_and_passthrough();
    test_standard_metaint8_and_chunk_splits();
    test_max_metadata_block_4080();
    test_parse_metadata_cases();
    test_reset_and_error_guards();
    print("icy tests ok\n");
}
