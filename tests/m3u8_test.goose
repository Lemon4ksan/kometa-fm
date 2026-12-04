// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: m3u8 tests ok
import std;
import kometa from "..";

fn expect_eq(a: const u8[:], b: const u8[:]) {
    assert(compare(a, b) == 0);
}

fn test_live_media_bom_crlf() {
    // Includes UTF-8 BOM, mixed CRLF and LF, PDT, discontinuity, and fractional EXTINF.
    let src = "\xEF\xBB\xBF#EXTM3U\r\n#EXT-X-VERSION:7\r\n#EXT-X-TARGETDURATION:6\r\n#EXT-X-MEDIA-SEQUENCE:1042\n#EXT-X-PROGRAM-DATE-TIME:2026-12-04T19:58:19.000Z\r\n#EXTINF:4.008,\r\nseg_1042.aac\r\n#EXT-X-DISCONTINUITY\n#EXTINF:6.006,News Break\nseg_1043.aac\r\n#EXTINF:10,\r\nseg_1044.aac";

    var cur, ok = kometa::m3u8_open(src);
    assert(ok);
    assert(cur.header.valid_magic);

    // Segment 0
    match kometa::m3u8_next(cur, src) {
        Segment s => {
            expect_eq(kometa::m3u8_slice(src, s.seg.uri), "seg_1042.aac");
            expect_eq(kometa::m3u8_slice(src, s.seg.title), "");
            expect_eq(
                kometa::m3u8_slice(src, s.seg.program_date_time),
                "2026-12-04T19:58:19.000Z",
            );
            assert(s.seg.duration_ms == 4008);
            assert(s.seg.sequence == 1042);
            assert(!s.seg.discontinuity);
            assert(s.seg.byte_range_len == -1);
            assert(s.seg.byte_range_off == -1);
        },
        _ => { abort("expected segment 0"); },
    }

    assert(cur.header.kind == kometa::M3u8PlaylistKind.Media);
    assert(cur.header.version == 7);
    assert(cur.header.target_duration_sec == 6);
    assert(cur.header.media_sequence == 1042);
    assert(!cur.header.end_list);

    // Segment 1 (with discontinuity & title)
    match kometa::m3u8_next(cur, src) {
        Segment s => {
            expect_eq(kometa::m3u8_slice(src, s.seg.uri), "seg_1043.aac");
            expect_eq(kometa::m3u8_slice(src, s.seg.title), "News Break");
            expect_eq(kometa::m3u8_slice(src, s.seg.program_date_time), "");
            assert(s.seg.duration_ms == 6006);
            assert(s.seg.sequence == 1043);
            assert(s.seg.discontinuity);
        },
        _ => { abort("expected segment 1"); },
    }

    // Segment 2 (integer duration, no trailing newline)
    match kometa::m3u8_next(cur, src) {
        Segment s => {
            expect_eq(kometa::m3u8_slice(src, s.seg.uri), "seg_1044.aac");
            assert(s.seg.duration_ms == 10000);
            assert(s.seg.sequence == 1044);
            assert(!s.seg.discontinuity);
        },
        _ => { abort("expected segment 2"); },
    }

    assert(kometa::m3u8_next(cur, src) == kometa::M3u8Item.End);
}

fn test_master_playlist_variants() {
    let src = "#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-STREAM-INF:BANDWIDTH=128000,AVERAGE-BANDWIDTH=112000,CODECS=\"mp4a.40.2,mp4a.40.5\",AUDIO=\"aac\"\nradio_low.m3u8\n#EXT-X-STREAM-INF:CODECS=\"mp4a.40.2,avc1.64001f\",BANDWIDTH=2560000,AUDIO=\"aac-hq\"\r\nradio_high.m3u8\r\n";

    var cur, ok = kometa::m3u8_open(src);
    assert(ok);

    match kometa::m3u8_next(cur, src) {
        Variant v => {
            expect_eq(kometa::m3u8_slice(src, v.var_info.uri), "radio_low.m3u8");
            expect_eq(kometa::m3u8_slice(src, v.var_info.codecs), "mp4a.40.2,mp4a.40.5");
            expect_eq(kometa::m3u8_slice(src, v.var_info.audio_group), "aac");
            assert(v.var_info.bandwidth == 128000);
            assert(v.var_info.avg_bandwidth == 112000);
        },
        _ => { abort("expected variant 0"); },
    }

    assert(cur.header.kind == kometa::M3u8PlaylistKind.Master);

    match kometa::m3u8_next(cur, src) {
        Variant v => {
            expect_eq(kometa::m3u8_slice(src, v.var_info.uri), "radio_high.m3u8");
            expect_eq(kometa::m3u8_slice(src, v.var_info.codecs), "mp4a.40.2,avc1.64001f");
            expect_eq(kometa::m3u8_slice(src, v.var_info.audio_group), "aac-hq");
            assert(v.var_info.bandwidth == 2560000);
            assert(v.var_info.avg_bandwidth == 0);
        },
        _ => { abort("expected variant 1"); },
    }

    assert(kometa::m3u8_next(cur, src) == kometa::M3u8Item.End);
}

fn test_fmp4_map_and_byterange() {
    let src = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:4\n#EXT-X-MAP:URI=\"init.mp4\",BYTERANGE=\"720@0\"\n#EXTINF:4.000,\n#EXT-X-BYTERANGE:16384@720\nstream.m4s\n#EXTINF:4.000,\n#EXT-X-BYTERANGE:8192\nstream.m4s\n";

    var cur, ok = kometa::m3u8_open(src);
    assert(ok);

    match kometa::m3u8_next(cur, src) {
        InitMap m => {
            expect_eq(kometa::m3u8_slice(src, m.map.uri), "init.mp4");
            assert(m.map.byte_range_len == 720);
            assert(m.map.byte_range_off == 0);
        },
        _ => { abort("expected init map"); },
    }

    match kometa::m3u8_next(cur, src) {
        Segment s => {
            expect_eq(kometa::m3u8_slice(src, s.seg.uri), "stream.m4s");
            assert(s.seg.duration_ms == 4000);
            assert(s.seg.byte_range_len == 16384);
            assert(s.seg.byte_range_off == 720);
            assert(s.seg.sequence == 0);
        },
        _ => { abort("expected fmp4 segment 0"); },
    }

    match kometa::m3u8_next(cur, src) {
        Segment s => {
            expect_eq(kometa::m3u8_slice(src, s.seg.uri), "stream.m4s");
            assert(s.seg.duration_ms == 4000);
            assert(s.seg.byte_range_len == 8192);
            assert(s.seg.byte_range_off == 17104);
            assert(s.seg.sequence == 1);
        },
        _ => { abort("expected fmp4 segment 1"); },
    }

    assert(kometa::m3u8_next(cur, src) == kometa::M3u8Item.End);
}

fn test_vod_endlist() {
    let src = "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5.0,\nvod_0.ts\n#EXT-X-ENDLIST\n";

    var cur, ok = kometa::m3u8_open(src);
    assert(ok);

    match kometa::m3u8_next(cur, src) {
        Segment s => {
            expect_eq(kometa::m3u8_slice(src, s.seg.uri), "vod_0.ts");
            assert(s.seg.duration_ms == 5000);
        },
        _ => { abort("expected vod segment"); },
    }

    assert(kometa::m3u8_next(cur, src) == kometa::M3u8Item.End);
    assert(cur.header.end_list);
}

fn test_invalid_and_error_handling() {
    // Missing #EXTM3U header
    let no_magic = "#EXT-X-TARGETDURATION:6\n#EXTINF:4.0,\nseg0.ts\n";
    let bad_cur, ok_magic = kometa::m3u8_open(no_magic);
    assert(!ok_magic);
    assert(!bad_cur.header.valid_magic);

    // Empty playlist
    let empty_cur, ok_empty = kometa::m3u8_open("");
    assert(!ok_empty);
    assert(!empty_cur.header.valid_magic);

    // Malformed #EXTINF duration returns Error and rolls cursor back
    let bad_extinf = "#EXTM3U\n#EXTINF:abc,\nseg0.ts\n";
    var cur, ok_open = kometa::m3u8_open(bad_extinf);
    assert(ok_open);
    let pos_before = cur.pos;
    assert(kometa::m3u8_next(cur, bad_extinf) == kometa::M3u8Item.Error);
    assert(cur.pos == pos_before);

    // Unterminated quote in STREAM-INF
    let bad_quote = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=64000,CODECS=\"mp4a.40.2\nlow.m3u8\n";
    var qcur, ok_q = kometa::m3u8_open(bad_quote);
    assert(ok_q);
    assert(kometa::m3u8_next(qcur, bad_quote) == kometa::M3u8Item.Error);

    // Clamping behavior of m3u8_slice
    let sample = "hello";
    expect_eq(kometa::m3u8_slice(sample, kometa::M3u8Span { start: -10, end: 2 }), "he");
    expect_eq(kometa::m3u8_slice(sample, kometa::M3u8Span { start: 3, end: 99 }), "lo");
    expect_eq(kometa::m3u8_slice(sample, kometa::M3u8Span { start: 4, end: 2 }), "");
}

fn main() {
    test_live_media_bom_crlf();
    test_master_playlist_variants();
    test_fmp4_map_and_byterange();
    test_vod_endlist();
    test_invalid_and_error_handling();
    print("m3u8 tests ok\n");
}
