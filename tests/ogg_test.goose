// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: ogg tests ok
import std;
import kometa from "..";

fn push_u32_le<B>(out: B&, val: u32) {
    assert(out.len + 4 <= out.cap);
    out.push((val & 0xFF) as! u8);
    out.push(((val >> 8) & 0xFF) as! u8);
    out.push(((val >> 16) & 0xFF) as! u8);
    out.push(((val >> 24) & 0xFF) as! u8);
}

fn push_u64_le<B>(out: B&, val: u64) {
    assert(out.len + 8 <= out.cap);
    out.push((val & 0xFF) as! u8);
    out.push(((val >> 8) & 0xFF) as! u8);
    out.push(((val >> 16) & 0xFF) as! u8);
    out.push(((val >> 24) & 0xFF) as! u8);
    out.push(((val >> 32) & 0xFF) as! u8);
    out.push(((val >> 40) & 0xFF) as! u8);
    out.push(((val >> 48) & 0xFF) as! u8);
    out.push(((val >> 56) & 0xFF) as! u8);
}

fn append_comment_str<B>(out: B&, text: const u8[:]) {
    push_u32_le(out, text.len as! u32);
    assert(out.len + text.len <= out.cap);
    out.append(text);
}

fn append_ogg_page<B>(
    out:     B&,
    flags:   u8,
    granule: u64,
    serial:  u32,
    seq_num: u32,
    body:    const u8[:],
) {
    let page_start = out.len;
    assert(out.len + kometa::OGG_MIN_HEADER_LEN <= out.cap);
    out.append(kometa::OGG_CAPTURE_PATTERN);
    out.push(0);
    out.push(flags);
    push_u64_le(out, granule);
    push_u32_le(out, serial);
    push_u32_le(out, seq_num);
    push_u32_le(out, 0);

    if body.len == 0 {
        out.push(0);
    } else {
        let full_segs = body.len / 255;
        let rem_len = body.len % 255;
        let seg_count = full_segs + 1;
        assert(seg_count <= 255);
        assert(out.len + 1 + seg_count + body.len <= out.cap);
        out.push(seg_count as! u8);
        for i in full_segs {
            out.push(255);
        }
        out.push(rem_len as! u8);
        out.append(body);
    }

    let ok = kometa::ogg_write_page_crc(out[page_start..out.len]);
    assert(ok);
}

fn test_crc32_vectors() {
    assert(kometa::OGG_CRC_TABLE[0] == 0x00000000);
    assert(kometa::OGG_CRC_TABLE[1] == kometa::OGG_CRC_POLY);
    assert(kometa::OGG_CRC_TABLE[2] == 0x09823B6E);
    assert(kometa::OGG_CRC_TABLE[255] == 0xB1F740B4);

    assert(kometa::ogg_crc32("") == 0x00000000);
    assert(kometa::ogg_crc32("OggS") == 0x5FB0A94F);
    assert(kometa::ogg_crc32("123456789") == 0x89A1897F);

    var short_buf: u8[16] = [0; 16];
    assert(!kometa::ogg_write_page_crc(short_buf));
    assert(!kometa::ogg_verify_page_crc(short_buf));

    var page: u8[..64] = [];
    append_ogg_page(page, kometa::OGG_FLAG_BOS, 0, 0x01020304, 0, "test");
    assert(page.len == 32);
    assert(kometa::ogg_verify_page_crc(page));

    let parsed, st = kometa::ogg_next_page(page, 0);
    assert(st == kometa::OggPageStatus.Found);
    assert(parsed.checksum == 0xD0E33D8D);
    assert(parsed.serial == 0x01020304);

    page[31] ^= 0x01;
    assert(!kometa::ogg_verify_page_crc(page));
}

fn test_chained_streams_and_comments() {
    var stream: u8[..4096] = [];

    // Stream 1: Opus (BOS + OpusTags + EOS)
    var opus_head: u8[..32] = [];
    opus_head.append("OpusHead");
    let opus_tail: u8[11] = [1, 2, 0x38, 0x01, 0x80, 0xBB, 0x00, 0x00, 0x00, 0x00, 0x00];
    opus_head.append(opus_tail);
    append_ogg_page(stream, kometa::OGG_FLAG_BOS, 0, 0x11223344, 0, opus_head);

    var opus_tags: u8[..256] = [];
    opus_tags.append("OpusTags");
    append_comment_str(opus_tags, "kometa-radio");
    push_u32_le(opus_tags, 2);
    append_comment_str(opus_tags, "ARTIST=Cream Soda");
    append_comment_str(opus_tags, "TITLE=Kometa");
    append_ogg_page(stream, 0, 0, 0x11223344, 1, opus_tags);

    let opus_audio: u8[4] = [0xAA, 0xBB, 0xCC, 0xDD];
    append_ogg_page(stream, kometa::OGG_FLAG_EOS, 96000, 0x11223344, 2, opus_audio);

    // Stream 2: Chained Vorbis with new serial, multi-segment page, and max u64 granule
    var vorbis_id: u8[..32] = [];
    vorbis_id.append("\x01vorbis");
    push_u32_le(vorbis_id, 0);
    vorbis_id.push(2);
    push_u32_le(vorbis_id, 44100);
    append_ogg_page(stream, kometa::OGG_FLAG_BOS, 0, 0x55667788, 0, vorbis_id);

    var vorbis_tags: u8[..256] = [];
    vorbis_tags.append("\x03vorbis");
    append_comment_str(vorbis_tags, "libVorbis");
    push_u32_le(vorbis_tags, 3);
    append_comment_str(vorbis_tags, "ARTIST=Radio Paradise");
    append_comment_str(vorbis_tags, "TITLE=Track=2");
    append_comment_str(vorbis_tags, "EMPTY=");
    vorbis_tags.push(0x01); // Vorbis framing bit
    append_ogg_page(stream, 0, 0, 0x55667788, 1, vorbis_tags);

    var multi_seg: u8[300] = [0x5A; 300];
    let zero_u64:   u64 = 0;
    let no_granule: u64 = ~zero_u64;
    append_ogg_page(
        stream,
        kometa::OGG_FLAG_CONTINUED | kometa::OGG_FLAG_EOS,
        no_granule,
        0x55667788,
        2,
        multi_seg,
    );

    // Stream 3: Chained FLAC BOS
    append_ogg_page(
        stream,
        kometa::OGG_FLAG_BOS | kometa::OGG_FLAG_EOS,
        0,
        0x99AABBCC,
        0,
        "\x7fFLAC\x01\x00\x00\x01fLaC",
    );

    // Walk page 1: Opus BOS
    var pos: i64 = 0;
    let p0, st0 = kometa::ogg_next_page(stream, pos);
    assert(st0 == kometa::OggPageStatus.Found);
    assert(p0.offset == 0);
    assert((p0.flags & kometa::OGG_FLAG_BOS) != 0);
    assert(p0.serial == 0x11223344);
    assert(p0.seq_num == 0);
    let body0 = stream[p0.offset + p0.header_len..p0.offset + p0.total_len];
    assert(kometa::ogg_identify_bos_codec(body0) == kometa::OggCodec.Opus);
    pos = p0.offset + p0.total_len;

    // Walk page 2: OpusTags
    let p1, st1 = kometa::ogg_next_page(stream, pos);
    assert(st1 == kometa::OggPageStatus.Found);
    assert(p1.serial == 0x11223344);
    assert(p1.seq_num == 1);
    let body1 = stream[p1.offset + p1.header_len..p1.offset + p1.total_len];
    var cur1, ok1 = kometa::ogg_open_comments(body1);
    assert(ok1);
    assert(cur1.valid);
    assert(cur1.remaining == 2);
    assert(body1[cur1.vendor_start..cur1.vendor_end] == "kometa-radio");

    let t1a, tok1a = kometa::ogg_next_comment(cur1, body1);
    assert(tok1a);
    assert(body1[t1a.key_start..t1a.key_end] == "ARTIST");
    assert(body1[t1a.val_start..t1a.val_end] == "Cream Soda");

    let t1b, tok1b = kometa::ogg_next_comment(cur1, body1);
    assert(tok1b);
    assert(body1[t1b.key_start..t1b.key_end] == "TITLE");
    assert(body1[t1b.val_start..t1b.val_end] == "Kometa");

    let t1c, tok1c = kometa::ogg_next_comment(cur1, body1);
    assert(!tok1c);
    assert(t1c.key_end == 0);
    assert(cur1.remaining == 0);
    pos = p1.offset + p1.total_len;

    // Walk page 3: Opus EOS
    let p2, st2 = kometa::ogg_next_page(stream, pos);
    assert(st2 == kometa::OggPageStatus.Found);
    assert((p2.flags & kometa::OGG_FLAG_EOS) != 0);
    assert(p2.granule_pos == 96000);
    assert(p2.body_len == 4);
    pos = p2.offset + p2.total_len;

    // Walk page 4: Chained Vorbis BOS
    let p3, st3 = kometa::ogg_next_page(stream, pos);
    assert(st3 == kometa::OggPageStatus.Found);
    assert((p3.flags & kometa::OGG_FLAG_BOS) != 0);
    assert(p3.serial == 0x55667788);
    let body3 = stream[p3.offset + p3.header_len..p3.offset + p3.total_len];
    assert(kometa::ogg_identify_bos_codec(body3) == kometa::OggCodec.Vorbis);
    pos = p3.offset + p3.total_len;

    // Walk page 5: Vorbis comments
    let p4, st4 = kometa::ogg_next_page(stream, pos);
    assert(st4 == kometa::OggPageStatus.Found);
    let body4 = stream[p4.offset + p4.header_len..p4.offset + p4.total_len];
    var cur4, ok4 = kometa::ogg_open_comments(body4);
    assert(ok4);
    assert(body4[cur4.vendor_start..cur4.vendor_end] == "libVorbis");

    let t4a, tok4a = kometa::ogg_next_comment(cur4, body4);
    assert(tok4a);
    assert(body4[t4a.key_start..t4a.key_end] == "ARTIST");
    assert(body4[t4a.val_start..t4a.val_end] == "Radio Paradise");

    let t4b, tok4b = kometa::ogg_next_comment(cur4, body4);
    assert(tok4b);
    assert(body4[t4b.key_start..t4b.key_end] == "TITLE");
    assert(body4[t4b.val_start..t4b.val_end] == "Track=2");

    let t4c, tok4c = kometa::ogg_next_comment(cur4, body4);
    assert(tok4c);
    assert(body4[t4c.key_start..t4c.key_end] == "EMPTY");
    assert(body4[t4c.val_start..t4c.val_end] == "");

    let t4d, tok4d = kometa::ogg_next_comment(cur4, body4);
    assert(!tok4d);
    assert(t4d.key_end == 0);
    pos = p4.offset + p4.total_len;

    // Walk page 6: Multi-segment Vorbis EOS with max granule
    let p5, st5 = kometa::ogg_next_page(stream, pos);
    assert(st5 == kometa::OggPageStatus.Found);
    assert((p5.flags & kometa::OGG_FLAG_CONTINUED) != 0);
    assert((p5.flags & kometa::OGG_FLAG_EOS) != 0);
    assert(p5.segment_count == 2);
    assert(p5.header_len == 29);
    assert(p5.body_len == 300);
    assert(p5.total_len == 329);
    assert(p5.granule_pos == no_granule);
    pos = p5.offset + p5.total_len;

    // Walk page 7: Chained FLAC BOS
    let p6, st6 = kometa::ogg_next_page(stream, pos);
    assert(st6 == kometa::OggPageStatus.Found);
    assert(p6.serial == 0x99AABBCC);
    let body6 = stream[p6.offset + p6.header_len..p6.offset + p6.total_len];
    assert(kometa::ogg_identify_bos_codec(body6) == kometa::OggCodec.Flac);
    pos = p6.offset + p6.total_len;

    // End of buffer
    let p_end, st_end = kometa::ogg_next_page(stream, pos);
    assert(st_end == kometa::OggPageStatus.NeedMore);
    assert(p_end.total_len == 0);

    // Unknown codec detection
    assert(kometa::ogg_identify_bos_codec("Theora") == kometa::OggCodec.Unknown);
    assert(kometa::ogg_identify_bos_codec("") == kometa::OggCodec.Unknown);
}

fn test_corruption_truncation_and_resync() {
    // 1. Garbage prefix before a valid page resyncs cleanly
    var buf: u8[..512] = [];
    let garbage: u8[4] = [0xDE, 0xAD, 0xBE, 0xEF];
    buf.append(garbage);
    buf.append("Ogg"); // incomplete capture pattern in garbage
    let expected_off = buf.len;
    append_ogg_page(buf, kometa::OGG_FLAG_BOS, 1234, 0x0A0B0C0D, 0, "OpusHead");

    let synced, st_sync = kometa::ogg_next_page(buf, 0);
    assert(st_sync == kometa::OggPageStatus.Found);
    assert(synced.offset == expected_off);
    assert(synced.serial == 0x0A0B0C0D);
    assert(synced.granule_pos == 1234);

    // 2. Corrupted byte yields BadCrc and resyncs to next valid page
    var two_pages: u8[..512] = [];
    append_ogg_page(two_pages, kometa::OGG_FLAG_BOS, 0, 0x11111111, 0, "first");
    let second_off = two_pages.len;
    append_ogg_page(two_pages, kometa::OGG_FLAG_EOS, 42, 0x22222222, 1, "second");

    // Corrupt a payload byte in page 1
    two_pages[second_off - 1] ^= 0xFF;
    let bad, st_bad = kometa::ogg_next_page(two_pages, 0);
    assert(st_bad == kometa::OggPageStatus.BadCrc);
    assert(bad.offset == 0);

    // Advance past bad.offset + 1 to resync to page 2
    let recovered, st_rec = kometa::ogg_next_page(two_pages, bad.offset + 1);
    assert(st_rec == kometa::OggPageStatus.Found);
    assert(recovered.offset == second_off);
    assert(recovered.serial == 0x22222222);

    // 3. Invalid stream structure version yields Invalid and resyncs
    var bad_ver: u8[..512] = [];
    append_ogg_page(bad_ver, kometa::OGG_FLAG_BOS, 0, 0x33333333, 0, "badv");
    bad_ver[4] = 1; // invalid version
    let next_off = bad_ver.len;
    append_ogg_page(bad_ver, kometa::OGG_FLAG_EOS, 99, 0x44444444, 0, "good");

    let inv, st_inv = kometa::ogg_next_page(bad_ver, 0);
    assert(st_inv == kometa::OggPageStatus.Invalid);
    assert(inv.offset == 0);

    let after_inv, st_after = kometa::ogg_next_page(bad_ver, inv.offset + 1);
    assert(st_after == kometa::OggPageStatus.Found);
    assert(after_inv.offset == next_off);
    assert(after_inv.serial == 0x44444444);

    // 4. Negative start_pos yields Invalid
    let p_neg, st_neg = kometa::ogg_next_page(buf, -1);
    assert(st_neg == kometa::OggPageStatus.Invalid);
    assert(p_neg.total_len == 0);

    // 5. Truncated inputs yield NeedMore
    let p_empty, st_empty = kometa::ogg_next_page("", 0);
    assert(st_empty == kometa::OggPageStatus.NeedMore);
    assert(p_empty.total_len == 0);

    let p_pat, st_pat = kometa::ogg_next_page("Ogg", 0);
    assert(st_pat == kometa::OggPageStatus.NeedMore);
    assert(p_pat.total_len == 0);

    let valid_slice = buf[expected_off..buf.len];
    let p_hdr, st_hdr = kometa::ogg_next_page(valid_slice[..15], 0);
    assert(st_hdr == kometa::OggPageStatus.NeedMore);
    assert(p_hdr.offset == 0);

    let p_lace, st_lace = kometa::ogg_next_page(valid_slice[..kometa::OGG_MIN_HEADER_LEN], 0);
    assert(st_lace == kometa::OggPageStatus.NeedMore);
    assert(p_lace.offset == 0);

    let p_body, st_body = kometa::ogg_next_page(valid_slice[..valid_slice.len - 1], 0);
    assert(st_body == kometa::OggPageStatus.NeedMore);
    assert(p_body.offset == 0);
}

fn test_malformed_comments_fail_closed() {
    // Unknown magic
    let c_magic, ok_magic = kometa::ogg_open_comments("BadMagic\x00\x00\x00\x00\x00\x00\x00\x00");
    assert(!ok_magic);
    assert(!c_magic.valid);

    // Truncated before vendor length
    let c_tv, ok_trunc_vlen = kometa::ogg_open_comments("OpusTags\x01\x02");
    assert(!ok_trunc_vlen);
    assert(!c_tv.valid);

    // Overflow vendor length (0xFFFFFFFF)
    var ovf_vendor: u8[..64] = [];
    ovf_vendor.append("OpusTags");
    push_u32_le(ovf_vendor, 0xFFFFFFFF);
    push_u32_le(ovf_vendor, 0);
    let c_ov, ok_ovf_vendor = kometa::ogg_open_comments(ovf_vendor);
    assert(!ok_ovf_vendor);
    assert(!c_ov.valid);

    // Truncated before comment count
    var trunc_cnt: u8[..64] = [];
    trunc_cnt.append("\x03vorbis");
    append_comment_str(trunc_cnt, "abc");
    trunc_cnt.push(0);
    let c_tc, ok_trunc_cnt = kometa::ogg_open_comments(trunc_cnt);
    assert(!ok_trunc_cnt);
    assert(!c_tc.valid);

    // Overflow comment count (0xFFFFFFFF)
    var ovf_cnt: u8[..64] = [];
    ovf_cnt.append("OpusTags");
    append_comment_str(ovf_cnt, "v");
    push_u32_le(ovf_cnt, 0xFFFFFFFF);
    let c_oc, ok_ovf_cnt = kometa::ogg_open_comments(ovf_cnt);
    assert(!ok_ovf_cnt);
    assert(!c_oc.valid);

    // Zero comments opens cleanly and yields false on next
    var zero_tags: u8[..64] = [];
    zero_tags.append("OpusTags");
    append_comment_str(zero_tags, "v");
    push_u32_le(zero_tags, 0);
    var cur_zero, ok_zero = kometa::ogg_open_comments(zero_tags);
    assert(ok_zero);
    assert(cur_zero.remaining == 0);
    let s_zero, next_zero = kometa::ogg_next_comment(cur_zero, zero_tags);
    assert(!next_zero);
    assert(s_zero.key_end == 0);

    // Truncated comment entry length fails closed and rolls back cursor
    var trunc_entry: u8[..64] = [];
    trunc_entry.append("OpusTags");
    append_comment_str(trunc_entry, "v");
    push_u32_le(trunc_entry, 1);
    push_u32_le(trunc_entry, 50); // claims 50 bytes, only 3 present
    trunc_entry.append("A=B");
    var cur_te, ok_te = kometa::ogg_open_comments(trunc_entry);
    assert(ok_te);
    let saved_pos_te = cur_te.pos;
    let saved_rem_te = cur_te.remaining;
    let s_te, next_te = kometa::ogg_next_comment(cur_te, trunc_entry);
    assert(!next_te);
    assert(s_te.key_end == 0);
    assert(cur_te.pos == saved_pos_te);
    assert(cur_te.remaining == saved_rem_te);

    // Overflow comment entry length (0xFFFFFFFF) fails closed and rolls back cursor
    var ovf_entry: u8[..64] = [];
    ovf_entry.append("OpusTags");
    append_comment_str(ovf_entry, "v");
    push_u32_le(ovf_entry, 1);
    push_u32_le(ovf_entry, 0xFFFFFFFF);
    var cur_oe, ok_oe = kometa::ogg_open_comments(ovf_entry);
    assert(ok_oe);
    let saved_pos_oe = cur_oe.pos;
    let s_oe, next_oe = kometa::ogg_next_comment(cur_oe, ovf_entry);
    assert(!next_oe);
    assert(s_oe.key_end == 0);
    assert(cur_oe.pos == saved_pos_oe);
    assert(cur_oe.remaining == 1);

    // Comment missing '=' fails closed and rolls back cursor
    var no_eq: u8[..64] = [];
    no_eq.append("OpusTags");
    append_comment_str(no_eq, "v");
    push_u32_le(no_eq, 1);
    append_comment_str(no_eq, "MALFORMED");
    var cur_neq, ok_neq = kometa::ogg_open_comments(no_eq);
    assert(ok_neq);
    let saved_pos_neq = cur_neq.pos;
    let s_neq, next_neq = kometa::ogg_next_comment(cur_neq, no_eq);
    assert(!next_neq);
    assert(s_neq.key_end == 0);
    assert(cur_neq.pos == saved_pos_neq);
    assert(cur_neq.remaining == 1);

    // Comment with empty key ("=val") fails closed and rolls back cursor
    var empty_key: u8[..64] = [];
    empty_key.append("OpusTags");
    append_comment_str(empty_key, "v");
    push_u32_le(empty_key, 1);
    append_comment_str(empty_key, "=val");
    var cur_ek, ok_ek = kometa::ogg_open_comments(empty_key);
    assert(ok_ek);
    let saved_pos_ek = cur_ek.pos;
    let s_ek, next_ek = kometa::ogg_next_comment(cur_ek, empty_key);
    assert(!next_ek);
    assert(s_ek.key_end == 0);
    assert(cur_ek.pos == saved_pos_ek);
    assert(cur_ek.remaining == 1);
}

fn main() {
    test_crc32_vectors();
    test_chained_streams_and_comments();
    test_corruption_truncation_and_resync();
    test_malformed_comments_fail_closed();
    print("ogg tests ok\n");
}
