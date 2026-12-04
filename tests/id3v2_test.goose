// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: id3v2 tests ok
import std;
import kometa from "..";

fn assert_text_frame(
    buf:           const u8[:],
    pos:           i64&,
    expected_id:   const u8[:],
    expected_text: const u8[:],
) {
    assert(pos + kometa::ID3V2_FRAME_HEADER_LEN <= buf.len);
    assert(buf[pos..pos + 4] == expected_id);

    let frame_size_u32, size_ok = kometa::id3v2_decode_synchsafe(buf[pos + 4..pos + 8]);
    assert(size_ok);
    let frame_size: i64 = frame_size_u32;
    assert(frame_size == 1 + expected_text.len);

    assert(buf[pos + 8] == 0);
    assert(buf[pos + 9] == 0);

    let payload_start = pos + kometa::ID3V2_FRAME_HEADER_LEN;
    assert(payload_start + frame_size <= buf.len);
    assert(buf[payload_start] == kometa::ID3V2_ENC_UTF8);
    assert(buf[payload_start + 1..payload_start + frame_size] == expected_text);

    pos = payload_start + frame_size;
}

fn test_synchsafe_roundtrip() {
    let vals: u32[10] = [
        0,
        1,
        127,
        128,
        255,
        256,
        257,
        16383,
        16384,
        kometa::ID3V2_MAX_SYNCHSAFE,
    ];
    for v in vals {
        let enc, enc_ok = kometa::id3v2_encode_synchsafe(v);
        assert(enc_ok);
        for i in 4 {
            assert((enc[i] & 0x80) == 0);
        }
        let dec, dec_ok = kometa::id3v2_decode_synchsafe(enc);
        assert(dec_ok);
        assert(dec == v);
    }

    // Verify exact byte encodings for boundary values.
    let e0, ok0 = kometa::id3v2_encode_synchsafe(0);
    assert(ok0 && e0[0] == 0 && e0[1] == 0 && e0[2] == 0 && e0[3] == 0);

    let e127, ok127 = kometa::id3v2_encode_synchsafe(127);
    assert(ok127 && e127[0] == 0 && e127[1] == 0 && e127[2] == 0 && e127[3] == 0x7F);

    let e128, ok128 = kometa::id3v2_encode_synchsafe(128);
    assert(ok128 && e128[0] == 0 && e128[1] == 0 && e128[2] == 1 && e128[3] == 0);

    let e257, ok257 = kometa::id3v2_encode_synchsafe(257);
    assert(ok257 && e257[0] == 0 && e257[1] == 0 && e257[2] == 2 && e257[3] == 1);

    let emax, okmax = kometa::id3v2_encode_synchsafe(0x0FFFFFFF);
    assert(okmax && emax[0] == 0x7F && emax[1] == 0x7F && emax[2] == 0x7F && emax[3] == 0x7F);

    // Reject values exceeding 28-bit maximum.
    let ov1_raw, over1 = kometa::id3v2_encode_synchsafe(0x10000000);
    assert(!over1 && ov1_raw[0] == 0);
    let ov2_raw, over2 = kometa::id3v2_encode_synchsafe(0xFFFFFFFF);
    assert(!over2 && ov2_raw[0] == 0);

    // Reject short inputs.
    let short3: u8[3] = [0, 0, 0];
    let sv0, short_ok0 = kometa::id3v2_decode_synchsafe("");
    let sv3, short_ok3 = kometa::id3v2_decode_synchsafe(short3);
    assert(!short_ok0 && sv0 == 0);
    assert(!short_ok3 && sv3 == 0);

    // Reject any byte with MSB (0x80) set.
    let bad0:    u8[4] = [0x80, 0, 0, 0];
    let bad1:    u8[4] = [0, 0x80, 0, 0];
    let bad2:    u8[4] = [0, 0, 0x80, 0];
    let bad3:    u8[4] = [0, 0, 0, 0x80];
    let bad_all: u8[4] = [0xFF, 0xFF, 0xFF, 0xFF];

    let bv0, b0_ok = kometa::id3v2_decode_synchsafe(bad0);
    let bv1, b1_ok = kometa::id3v2_decode_synchsafe(bad1);
    let bv2, b2_ok = kometa::id3v2_decode_synchsafe(bad2);
    let bv3, b3_ok = kometa::id3v2_decode_synchsafe(bad3);
    let bvall, ball_ok = kometa::id3v2_decode_synchsafe(bad_all);
    assert(!b0_ok && !b1_ok && !b2_ok && !b3_ok && !ball_ok);
    assert(bv0 == 0 && bv1 == 0 && bv2 == 0 && bv3 == 0 && bvall == 0);
}

fn test_parse_header() {
    // Valid ID3v2.4.0 header without footer.
    let raw_no_footer: u8[10] = ['I', 'D', '3', 4, 0, 0x00, 0, 0, 2, 1];
    let h1, ok1 = kometa::id3v2_parse_header(raw_no_footer);
    assert(ok1);
    assert(h1.major == 4);
    assert(h1.revision == 0);
    assert(h1.flags == 0x00);
    assert(h1.payload_size == 257);
    assert(h1.total_size == 267);

    // Valid ID3v2.4.0 header with footer flag (0x10) adding 10 bytes to total_size.
    let raw_footer: u8[10] = ['I', 'D', '3', 4, 0, 0x10, 0, 0, 2, 1];
    let h2, ok2 = kometa::id3v2_parse_header(raw_footer);
    assert(ok2);
    assert(h2.major == 4);
    assert(h2.revision == 0);
    assert(h2.flags == 0x10);
    assert(h2.payload_size == 257);
    assert(h2.total_size == 277);

    // Valid ID3v2.3.0 zero-payload header.
    let raw_v23: u8[10] = ['I', 'D', '3', 3, 0, 0x00, 0, 0, 0, 0];
    let h3, ok3 = kometa::id3v2_parse_header(raw_v23);
    assert(ok3);
    assert(h3.major == 3 && h3.revision == 0 && h3.payload_size == 0 && h3.total_size == 10);

    // Reject truncated header.
    let trunc: u8[9] = ['I', 'D', '3', 4, 0, 0, 0, 0, 0];
    let h_trunc, trunc_ok = kometa::id3v2_parse_header(trunc);
    assert(!trunc_ok && h_trunc.total_size == 0);

    // Reject bad magic.
    let bad_magic: u8[10] = ['I', 'D', '2', 4, 0, 0, 0, 0, 0, 0];
    let h_magic, magic_ok = kometa::id3v2_parse_header(bad_magic);
    assert(!magic_ok && h_magic.total_size == 0);

    // Reject invalid 0xFF major or revision bytes.
    let bad_major: u8[10] = ['I', 'D', '3', 0xFF, 0, 0, 0, 0, 0, 0];
    let bad_rev:   u8[10] = ['I', 'D', '3', 4, 0xFF, 0, 0, 0, 0, 0];
    let h_major, major_ok = kometa::id3v2_parse_header(bad_major);
    let h_rev, rev_ok = kometa::id3v2_parse_header(bad_rev);
    assert(!major_ok && h_major.total_size == 0);
    assert(!rev_ok && h_rev.total_size == 0);

    // Reject non-synchsafe payload size in header.
    let bad_size: u8[10] = ['I', 'D', '3', 4, 0, 0, 0, 0, 0x80, 1];
    let h_size, size_ok = kometa::id3v2_parse_header(bad_size);
    assert(!size_ok && h_size.total_size == 0);
}

fn test_write_clip_tag_full() {
    let title:   const u8[:] = "Крем Сода - Комета";
    let artist:  const u8[:] = "Крем Сода";
    let album:   const u8[:] = "Комета";
    let station: const u8[:] = "STVOL.FM";
    let year:    const u8[:] = "2026";

    assert(title.len == 32);
    assert(artist.len == 17);
    assert(album.len == 12);

    let meta = kometa::Id3v2ClipMeta {
        title:   title,
        artist:  artist,
        album:   album,
        station: station,
        year:    year,
        ..
    };

    var buf: u8[..1024] = [];
    let written, ok = kometa::id3v2_write_clip_tag(meta, buf);
    assert(ok);
    assert(written == buf.len);

    // Header must parse back cleanly and match exact total size.
    let hdr, hdr_ok = kometa::id3v2_parse_header(buf);
    assert(hdr_ok);
    assert(hdr.major == 4);
    assert(hdr.revision == 0);
    assert(hdr.flags == 0);
    assert(hdr.total_size == written);
    let payload_len: i64 = hdr.payload_size;
    assert(payload_len == written - kometa::ID3V2_HEADER_LEN);

    // Verify exact layout of all 6 frames in order.
    var pos: i64 = kometa::ID3V2_HEADER_LEN;
    assert_text_frame(buf, pos, "TIT2", title);
    assert_text_frame(buf, pos, "TPE1", artist);
    assert_text_frame(buf, pos, "TALB", album);
    assert_text_frame(buf, pos, "TRSN", station);
    assert_text_frame(buf, pos, "TDRC", year);
    assert_text_frame(buf, pos, "TENC", "kometa-fm");
    assert(pos == written);

    // Verify custom encoder and skipping of empty metadata fields.
    let minimal = kometa::Id3v2ClipMeta {
        title:   "Live Cut",
        encoder: "radio-cut-v2",
        ..
    };
    var min_buf: u8[..256] = [];
    let min_written, min_ok = kometa::id3v2_write_clip_tag(minimal, min_buf);
    assert(min_ok);
    assert(min_written == min_buf.len);
    let min_hdr, min_hdr_ok = kometa::id3v2_parse_header(min_buf);
    assert(min_hdr_ok && min_hdr.total_size == min_written);

    var min_pos: i64 = kometa::ID3V2_HEADER_LEN;
    assert_text_frame(min_buf, min_pos, "TIT2", "Live Cut");
    assert_text_frame(min_buf, min_pos, "TENC", "radio-cut-v2");
    assert(min_pos == min_written);

    // Verify appending tag after pre-existing prefix bytes backpatches the right offset.
    var prefixed: u8[..256] = [];
    prefixed.append("PRE");
    let pre_written, pre_ok = kometa::id3v2_write_clip_tag(minimal, prefixed);
    assert(pre_ok);
    assert(prefixed.len == 3 + pre_written);
    assert(prefixed[0..3] == "PRE");
    let pre_hdr, pre_hdr_ok = kometa::id3v2_parse_header(prefixed[3..]);
    assert(pre_hdr_ok && pre_hdr.total_size == pre_written);
}

fn test_text_frame_validation() {
    var buf: u8[..128] = [];

    // Empty text with a valid frame ID is a no-op returning true.
    assert(kometa::id3v2_append_text_frame("TIT2", "", buf));
    assert(buf.len == 0);

    // Invalid frame IDs must fail without modifying the output buffer.
    assert(!kometa::id3v2_append_text_frame("", "x", buf));
    assert(!kometa::id3v2_append_text_frame("TIT", "x", buf));
    assert(!kometa::id3v2_append_text_frame("TIT22", "x", buf));
    assert(!kometa::id3v2_append_text_frame("tit2", "x", buf));
    assert(!kometa::id3v2_append_text_frame("TI-2", "x", buf));
    assert(!kometa::id3v2_append_text_frame("TI 2", "x", buf));
    assert(!kometa::id3v2_append_text_frame("bad!", "", buf));
    assert(buf.len == 0);
}

fn test_apic_frame() {
    let dummy_jpeg: u8[8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9];
    var buf: u8[..256] = [];

    let ok = kometa::id3v2_append_apic_frame("image/jpeg", 0x03, "", dummy_jpeg, buf);
    assert(ok);

    // Expected payload: 1 (UTF-8) + 10 ("image/jpeg") + 1 (NUL) + 1 (0x03) + 0 (desc) + 1 (NUL) + 8 = 22.
    assert(buf.len == 10 + 22);
    assert(buf[0..4] == "APIC");
    let apic_size, size_ok = kometa::id3v2_decode_synchsafe(buf[4..8]);
    assert(size_ok && apic_size == 22);
    assert(buf[8] == 0 && buf[9] == 0);
    assert(buf[10] == kometa::ID3V2_ENC_UTF8);
    assert(buf[11..21] == "image/jpeg");
    assert(buf[21] == 0);
    assert(buf[22] == 0x03);
    assert(buf[23] == 0);
    assert(buf[24..32] == dummy_jpeg);

    // Non-empty UTF-8 description.
    let desc: const u8[:] = "Обложка";
    var buf2: u8[..256] = [];
    assert(kometa::id3v2_append_apic_frame("image/png", 0x03, desc, dummy_jpeg, buf2));
    let expected_payload = 4 + 9 + desc.len + dummy_jpeg.len;
    assert(buf2.len == 10 + expected_payload);
    let sz2, sz2_ok = kometa::id3v2_decode_synchsafe(buf2[4..8]);
    assert(sz2_ok);
    let sz2_i64: i64 = sz2;
    assert(sz2_i64 == expected_payload);
    assert(buf2[10] == kometa::ID3V2_ENC_UTF8);
    assert(buf2[11..20] == "image/png");
    assert(buf2[20] == 0);
    assert(buf2[21] == 0x03);
    let desc_end = 22 + desc.len;
    assert(buf2[22..desc_end] == desc);
    assert(buf2[desc_end] == 0);
    assert(buf2[desc_end + 1..desc_end + 1 + dummy_jpeg.len] == dummy_jpeg);

    // Reject empty image bytes and embedded NULs in MIME or description.
    var bad_buf: u8[..128] = [];
    assert(!kometa::id3v2_append_apic_frame("image/jpeg", 0x03, "", "", bad_buf));
    assert(!kometa::id3v2_append_apic_frame("image\0jpeg", 0x03, "", dummy_jpeg, bad_buf));
    assert(!kometa::id3v2_append_apic_frame("image/jpeg", 0x03, "a\0b", dummy_jpeg, bad_buf));
    assert(bad_buf.len == 0);
}

fn test_capacity_overflow_rollback() {
    // 1. Text frame capacity overflow leaves pre-existing bytes untouched.
    var small_txt: u8[..20] = [];
    small_txt.append("KEEP");
    // Needs 10 + 1 + 6 = 17 bytes, only 16 remaining.
    assert(!kometa::id3v2_append_text_frame("TIT2", "123456", small_txt));
    assert(small_txt.len == 4);
    assert(small_txt[0..4] == "KEEP");

    // 2. APIC frame capacity overflow leaves pre-existing bytes untouched.
    let dummy_jpeg: u8[8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9];
    var small_apic: u8[..24] = [];
    small_apic.append("KEEP");
    // Needs 32 bytes, only 20 remaining.
    assert(!kometa::id3v2_append_apic_frame("image/jpeg", 0x03, "", dummy_jpeg, small_apic));
    assert(small_apic.len == 4);
    assert(small_apic[0..4] == "KEEP");

    // 3. Full clip tag overflow mid-write (after header + first frame) rolls back completely.
    let meta = kometa::Id3v2ClipMeta {
        title:   "Крем Сода - Комета",
        artist:  "Крем Сода",
        station: "STVOL.FM",
        ..
    };
    var small_tag: u8[..60] = [];
    small_tag.append("KEEP");
    // Header (10) + TIT2 (43) = 53 fits, then TPE1 (28) overflows cap 60 -> must roll back to 4.
    let w1, ok1 = kometa::id3v2_write_clip_tag(meta, small_tag);
    assert(!ok1);
    assert(w1 == 0);
    assert(small_tag.len == 4);
    assert(small_tag[0..4] == "KEEP");

    // 4. Full clip tag overflow at header stage (< 10 bytes remaining) rolls back cleanly.
    var tiny_tag: u8[..8] = [];
    tiny_tag.append("AB");
    let w2, ok2 = kometa::id3v2_write_clip_tag(meta, tiny_tag);
    assert(!ok2);
    assert(w2 == 0);
    assert(tiny_tag.len == 2);
    assert(tiny_tag[0..2] == "AB");
}

fn main() {
    test_synchsafe_roundtrip();
    test_parse_header();
    test_write_clip_tag_full();
    test_text_frame_validation();
    test_apic_frame();
    test_capacity_overflow_rollback();
    print("id3v2 tests ok\n");
}
