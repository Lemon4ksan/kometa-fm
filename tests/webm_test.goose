// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: webm tests ok
import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

fn push_be_u16<B>(out: B&, v: u16) {
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_be_u32<B>(out: B&, v: u32) {
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_be_u64<B>(out: B&, v: u64) {
    out.push(((v >> 56) & 0xFF) as! u8);
    out.push(((v >> 48) & 0xFF) as! u8);
    out.push(((v >> 40) & 0xFF) as! u8);
    out.push(((v >> 32) & 0xFF) as! u8);
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_id<B>(out: B&, id: u32) {
    if id <= 0xFF {
        out.push(id as! u8);
    } else if id <= 0xFFFF {
        push_be_u16(out, id as! u16);
    } else if id <= 0xFFFFFF {
        out.push(((id >> 16) & 0xFF) as! u8);
        out.push(((id >> 8) & 0xFF) as! u8);
        out.push((id & 0xFF) as! u8);
    } else {
        push_be_u32(out, id);
    }
}

fn push_vint_u64<B>(out: B&, v: u64) {
    if v < 0x7F {
        out.push((0x80 | v) as! u8);
    } else if v < 0x3FFF {
        push_be_u16(out, (0x4000 | v) as! u16);
    } else {
        out.push((0x10 | ((v >> 24) & 0x0F)) as! u8);
        out.push(((v >> 16) & 0xFF) as! u8);
        out.push(((v >> 8) & 0xFF) as! u8);
        out.push((v & 0xFF) as! u8);
    }
}

fn push_vint_s64<B>(out: B&, delta: i64) {
    if delta >= -63 && delta <= 63 {
        let u: u64 = (delta + 63) as! u64;
        out.push((0x80 | u) as! u8);
    } else {
        let u: u64 = (delta + 8191) as! u64;
        push_be_u16(out, (0x4000 | u) as! u16);
    }
}

fn push_xiph_len<B>(out: B&, n: i64) {
    var rem = n;
    while rem >= 255 {
        out.push(255);
        rem -= 255;
    }
    out.push(rem as! u8);
}

fn begin_elem4<B>(out: B&, id: u32) -> i64 {
    push_id(out, id);
    let sz_pos = out.len;
    push_be_u32(out, 0x1000_0000);
    return sz_pos;
}

fn end_elem4<B>(out: B&, sz_pos: i64) {
    let payload_len = out.len - (sz_pos + 4);
    let raw: u32 = 0x1000_0000 | (payload_len as! u32);
    out[sz_pos] = ((raw >> 24) & 0xFF) as! u8;
    out[sz_pos + 1] = ((raw >> 16) & 0xFF) as! u8;
    out[sz_pos + 2] = ((raw >> 8) & 0xFF) as! u8;
    out[sz_pos + 3] = (raw & 0xFF) as! u8;
}

fn push_elem_uint<B>(out: B&, id: u32, val: u64) {
    push_id(out, id);
    if val <= 0xFF {
        push_vint_u64(out, 1);
        out.push(val as! u8);
    } else if val <= 0xFFFF {
        push_vint_u64(out, 2);
        push_be_u16(out, val as! u16);
    } else if val <= 0xFFFF_FFFF {
        push_vint_u64(out, 4);
        push_be_u32(out, val as! u32);
    } else {
        push_vint_u64(out, 8);
        push_be_u64(out, val);
    }
}

fn push_elem_sint<B>(out: B&, id: u32, val: i64) {
    push_id(out, id);
    push_vint_u64(out, 4);
    push_be_u32(out, val as! u32);
}

fn push_elem_bytes<B>(out: B&, id: u32, data: const u8[:]) {
    push_id(out, id);
    push_vint_u64(out, data.len as! u64);
    out.append(data);
}

fn push_elem_f64_bits<B>(out: B&, id: u32, bits: u64) {
    push_id(out, id);
    push_vint_u64(out, 8);
    push_be_u64(out, bits);
}

fn append_ebml_header<B>(out: B&, doc_type: const u8[:]) {
    let e = begin_elem4(out, kometa::WEBM_ID_EBML);
    push_elem_uint(out, kometa::WEBM_ID_EBML_VERSION, 1);
    push_elem_uint(out, kometa::WEBM_ID_EBML_READ_VERSION, 1);
    push_elem_uint(out, kometa::WEBM_ID_EBML_MAX_ID_LEN, 4);
    push_elem_uint(out, kometa::WEBM_ID_EBML_MAX_SIZE_LEN, 8);
    push_elem_bytes(out, kometa::WEBM_ID_DOC_TYPE, doc_type);
    push_elem_uint(out, kometa::WEBM_ID_DOC_TYPE_VERSION, 4);
    push_elem_uint(out, kometa::WEBM_ID_DOC_TYPE_READ_VERSION, 2);
    end_elem4(out, e);
}

fn append_opus_head<B>(out: B&, ch: u8, pre_skip: u16, sr: u32) {
    out.append("OpusHead");
    out.push(1);
    out.push(ch);
    out.push((pre_skip & 0xFF) as! u8);
    out.push(((pre_skip >> 8) & 0xFF) as! u8);
    out.push((sr & 0xFF) as! u8);
    out.push(((sr >> 8) & 0xFF) as! u8);
    out.push(((sr >> 16) & 0xFF) as! u8);
    out.push(((sr >> 24) & 0xFF) as! u8);
    push_be_u16(out, 0);
    out.push(0);
}

fn append_vorbis_priv<B>(out: B&, setup_len: i64) {
    out.push(2); // 3 packets
    push_xiph_len(out, 30);
    push_xiph_len(out, 11);

    // Packet 0: \x01vorbis (30 bytes), 2ch, 44100 Hz
    out.push(1);
    out.append("vorbis");
    for i in 0..4 { out.push(0); } // version 0
    out.push(2); // channels
    out.push(0x44);
    out.push(0xAC);
    out.push(0);
    out.push(0); // 44100 LE
    for i in 0..12 { out.push(0); }
    out.push(0xB8);
    out.push(1);

    // Packet 1: \x03vorbis + 4 bytes comment (11 bytes total)
    out.push(3);
    out.append("vorbis");
    out.append("CMNT");

    // Packet 2: \x05vorbis + padding up to setup_len
    out.push(5);
    out.append("vorbis");
    for i in 7..setup_len {
        out.push((i & 0x7F) as! u8);
    }
}

fn append_flac_streaminfo_bytes<B>(out: B&, sr: u32, ch: u8, bps: u8) {
    push_be_u16(out, 4096); // min_block_size
    push_be_u16(out, 4096); // max_block_size
    for i in 0..6 { out.push(0); } // min/max frame size
    let sr_hi = (sr >> 12) & 0xFF;
    let sr_mid = (sr >> 4) & 0xFF;
    let sr_lo = (sr & 0x0F) << 4;
    let ch_bits = (((ch - 1) & 0x07) << 1) as u32;
    let bps_hi = (((bps - 1) >> 4) & 0x01) as u32;
    let bps_lo = (((bps - 1) & 0x0F) << 4) as u32;
    out.push(sr_hi as! u8);
    out.push(sr_mid as! u8);
    out.push((sr_lo | ch_bits | bps_hi) as! u8);
    out.push(bps_lo as! u8);
    push_be_u32(out, 44100); // total_samples low
    for i in 0..16 { out.push((i + 1) as! u8); } // MD5
}

fn append_block_hdr<B>(out: B&, track_num: u64, rel_tc: i16, flags: u8) {
    push_vint_u64(out, track_num);
    push_be_u16(out, rel_tc as! u16);
    out.push(flags);
}

fn test_ebml_vints_probe_and_vorbis_xiph() {
    var hdr_ok: u8[..64] = [];
    append_ebml_header(hdr_ok, "webm");
    assert(kometa::webm_probe(hdr_ok));

    var hdr_mkv: u8[..64] = [];
    append_ebml_header(hdr_mkv, "matroska");
    assert(kometa::webm_probe(hdr_mkv));

    var hdr_bad: u8[..64] = [];
    append_ebml_header(hdr_bad, "avi");
    assert(!kometa::webm_probe(hdr_bad));

    assert(!kometa::webm_probe("RIFF\x00\x00\x00\x00WAVE"));
    assert(!kometa::webm_probe(""));

    // Invalid VINT ID: all-zero data bits (0x80) and all-one data bits (0xFF)
    let bad_id0: u8[4] = [0x80, 0x81, 0x00, 0x00];
    let _, st0 = kometa::webm_parse(bad_id0);
    assert(!st0.ok());
    let bad_id1: u8[4] = [0xFF, 0x81, 0x00, 0x00];
    let _, st1 = kometa::webm_parse(bad_id1);
    assert(!st1.ok());

    // Vorbis CodecPrivate Xiph 3-packet splitter (including >255 byte setup packet)
    var priv_buf: u8[..512] = [];
    append_vorbis_priv(priv_buf, 270);
    let p0, ok0 = kometa::vorbis_header_packet(priv_buf, 0);
    let p1, ok1 = kometa::vorbis_header_packet(priv_buf, 1);
    let p2, ok2 = kometa::vorbis_header_packet(priv_buf, 2);
    assert(ok0 && ok1 && ok2);
    assert(p0.len == 30 && p0[0] == 1 && p0[1] == 'v');
    assert(p1.len == 11 && p1[0] == 3 && p1[7] == 'C');
    assert(p2.len == 270 && p2[0] == 5 && p2[269] == (269 & 0x7F));
    let _, bad_idx = kometa::vorbis_header_packet(priv_buf, 3);
    assert(!bad_idx);

    // Multi-byte Xiph lacing (>= 255 in packet 0)
    var big_priv: u8[..512] = [];
    big_priv.push(2);
    push_xiph_len(big_priv, 260);
    push_xiph_len(big_priv, 5);
    for i in 0..260 { big_priv.push(0x11); }
    big_priv.append("12345");
    big_priv.append("SETUP");
    let bp0, bok0 = kometa::vorbis_header_packet(big_priv, 0);
    let bp1, bok1 = kometa::vorbis_header_packet(big_priv, 1);
    let bp2, bok2 = kometa::vorbis_header_packet(big_priv, 2);
    assert(bok0 && bok1 && bok2);
    assert(bp0.len == 260 && bp1 == "12345" && bp2 == "SETUP");
}

fn test_opus_webm_clusters_cues_and_seek() {
    var webm: u8[..1024] = [];
    append_ebml_header(webm, "webm");

    let seg_sz = begin_elem4(webm, kometa::WEBM_ID_SEGMENT);
    let seg_data_start = webm.len;

    // Info: TimecodeScale = 1_000_000 (1 ms), Duration = 80.0 (0x4054_0000_0000_0000)
    let info_sz = begin_elem4(webm, kometa::WEBM_ID_INFO);
    push_elem_uint(webm, kometa::WEBM_ID_TIMECODE_SCALE, 1_000_000);
    push_elem_f64_bits(webm, kometa::WEBM_ID_DURATION, 0x4054_0000_0000_0000);
    end_elem4(webm, info_sz);

    // Tracks: Track 1 = Video (skipped), Track 2 = Audio Opus
    let trks_sz = begin_elem4(webm, kometa::WEBM_ID_TRACKS);
    let vt_sz = begin_elem4(webm, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(webm, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(webm, kometa::WEBM_ID_TRACK_TYPE, 1); // video
    push_elem_bytes(webm, kometa::WEBM_ID_CODEC_ID, "V_VP9");
    end_elem4(webm, vt_sz);

    let at_sz = begin_elem4(webm, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(webm, kometa::WEBM_ID_TRACK_NUMBER, 2);
    push_elem_uint(webm, kometa::WEBM_ID_TRACK_UID, 42);
    push_elem_uint(webm, kometa::WEBM_ID_TRACK_TYPE, 2); // audio
    push_elem_bytes(webm, kometa::WEBM_ID_CODEC_ID, "A_OPUS");
    push_elem_uint(webm, kometa::WEBM_ID_CODEC_DELAY, 6_500_000);
    push_elem_uint(webm, kometa::WEBM_ID_SEEK_PRE_ROLL, 80_000_000);
    push_elem_uint(webm, kometa::WEBM_ID_DEFAULT_DURATION, 20_000_000);
    let aud_sz = begin_elem4(webm, kometa::WEBM_ID_AUDIO);
    push_elem_f64_bits(webm, kometa::WEBM_ID_SAMPLING_FREQ, 0x40E7_7000_0000_0000); // 48000.0
    push_elem_uint(webm, kometa::WEBM_ID_CHANNELS, 2);
    push_elem_uint(webm, kometa::WEBM_ID_BIT_DEPTH, 16);
    end_elem4(webm, aud_sz);
    var opus_priv: u8[..32] = [];
    append_opus_head(opus_priv, 2, 312, 48000);
    push_elem_bytes(webm, kometa::WEBM_ID_CODEC_PRIVATE, opus_priv);
    end_elem4(webm, at_sz);
    end_elem4(webm, trks_sz);

    // Cluster 0 @ Timecode = 0
    let cl0_off = webm.len;
    let cl0_sz = begin_elem4(webm, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(webm, kometa::WEBM_ID_TIMECODE, 0);

    // Video SimpleBlock (Track 1) skipped
    var vb: u8[..16] = [];
    append_block_hdr(vb, 1, 0, 0x80);
    vb.append("VID");
    push_elem_bytes(webm, kometa::WEBM_ID_SIMPLE_BLOCK, vb);

    // Audio SimpleBlock 0 (Track 2, rel_tc = 0, keyframe, no lacing)
    var ab0: u8[..32] = [];
    append_block_hdr(ab0, 2, 0, 0x80);
    ab0.append("OPUS_0");
    push_elem_bytes(webm, kometa::WEBM_ID_SIMPLE_BLOCK, ab0);

    // Audio BlockGroup 1 (Track 2, rel_tc = 20, duration = 20, discard_padding = 3_500_000)
    let bg_sz = begin_elem4(webm, kometa::WEBM_ID_BLOCK_GROUP);
    var ab1: u8[..32] = [];
    append_block_hdr(ab1, 2, 20, 0x00);
    ab1.append("OPUS_1");
    push_elem_bytes(webm, kometa::WEBM_ID_BLOCK, ab1);
    push_elem_uint(webm, kometa::WEBM_ID_BLOCK_DURATION, 20);
    push_elem_sint(webm, kometa::WEBM_ID_DISCARD_PADDING, 3_500_000);
    end_elem4(webm, bg_sz);
    end_elem4(webm, cl0_sz);

    // Cluster 1 @ Timecode = 40 -> Fixed lacing (2 frames: "AA", "BB")
    let cl1_off = webm.len;
    let cl1_sz = begin_elem4(webm, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(webm, kometa::WEBM_ID_TIMECODE, 40);
    var ab2: u8[..32] = [];
    append_block_hdr(ab2, 2, 0, 0x84); // lacing = 10 (Fixed), keyframe
    ab2.push(1); // 2 frames
    ab2.append("AABB");
    push_elem_bytes(webm, kometa::WEBM_ID_SIMPLE_BLOCK, ab2);
    end_elem4(webm, cl1_sz);

    // Cues indexing Cluster 0 (t=0) and Cluster 1 (t=40)
    let cues_sz = begin_elem4(webm, kometa::WEBM_ID_CUES);
    let cp0 = begin_elem4(webm, kometa::WEBM_ID_CUE_POINT);
    push_elem_uint(webm, kometa::WEBM_ID_CUE_TIME, 0);
    let tp0 = begin_elem4(webm, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    push_elem_uint(webm, kometa::WEBM_ID_CUE_TRACK, 2);
    push_elem_uint(webm, kometa::WEBM_ID_CUE_CLUSTER_POS, (cl0_off - seg_data_start) as! u64);
    end_elem4(webm, tp0);
    end_elem4(webm, cp0);

    let cp1 = begin_elem4(webm, kometa::WEBM_ID_CUE_POINT);
    push_elem_uint(webm, kometa::WEBM_ID_CUE_TIME, 40);
    let tp1 = begin_elem4(webm, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    push_elem_uint(webm, kometa::WEBM_ID_CUE_TRACK, 2);
    push_elem_uint(webm, kometa::WEBM_ID_CUE_CLUSTER_POS, (cl1_off - seg_data_start) as! u64);
    end_elem4(webm, tp1);
    end_elem4(webm, cp1);
    end_elem4(webm, cues_sz);

    end_elem4(webm, seg_sz);

    assert(kometa::webm_probe(webm));
    let info, st = kometa::webm_parse(webm);
    assert(st.ok());
    assert(info.doc_type == kometa::WebmDocType.Webm);
    assert(info.has_info && info.has_tracks && info.has_cues);
    assert(info.duration_ms() == 80 && info.timecode_scale_ns == 1_000_000);
    assert(info.audio.found && info.audio.track_number == 2);
    assert(info.audio.codec == kometa::WebmAudioCodec.Opus);
    assert(info.audio.sample_rate == 48000 && info.audio.channels == 2);
    assert(info.audio.codec_delay_ns == 6_500_000 && info.audio.seek_pre_roll_ns == 80_000_000);
    assert(info.audio.codec_private_bytes(webm) == opus_priv);

    var cur, ok_cur = kometa::webm_open_clusters(webm, info);
    assert(ok_cur);

    let s0, st0 = cur.next(webm);
    assert(st0.ok() && s0.slice(webm) == "OPUS_0" && s0.time_ns == 0 && s0.keyframe);
    let s1, st1 = cur.next(webm);
    assert(st1.ok() && s1.slice(webm) == "OPUS_1" && s1.time_ns == 20_000_000);
    assert(s1.duration_ns == 20_000_000 && s1.discard_padding_ns == 3_500_000 && s1.keyframe);
    let s2, st2 = cur.next(webm);
    assert(st2.ok() && s2.slice(webm) == "AA" && s2.time_ns == 40_000_000 && s2.lacing == kometa::WebmLacing.Fixed);
    let s3, st3 = cur.next(webm);
    assert(st3.ok() && s3.slice(webm) == "BB" && s3.time_ns == 60_000_000 && s3.time_us() == 60_000);
    let _, st4 = cur.next(webm);
    assert(st4 == kometa::WebmStatus.End);

    // Seek via Cues + block scan
    assert(kometa::webm_seek_time_ns(cur, webm, info, 25_000_000));
    let k0, sk0 = cur.next(webm);
    assert(sk0.ok() && k0.slice(webm) == "OPUS_1" && k0.time_ns == 20_000_000);

    assert(kometa::webm_seek_time_ns(cur, webm, info, 40_000_000));
    let k1, sk1 = cur.next(webm);
    assert(sk1.ok() && k1.slice(webm) == "AA" && k1.time_ns == 40_000_000);

    assert(kometa::webm_seek_time_ns(cur, webm, info, 65_000_000));
    let k2, sk2 = cur.next(webm);
    assert(sk2.ok() && k2.slice(webm) == "BB");

    assert(kometa::webm_seek_time_ns(cur, webm, info, 0));
    let k3, sk3 = cur.next(webm);
    assert(sk3.ok() && k3.slice(webm) == "OPUS_0");

    assert(kometa::webm_seek_time_ns(cur, webm, info, 120_000_000));
    let _, sk4 = cur.next(webm);
    assert(sk4 == kometa::WebmStatus.End);
}

fn test_vorbis_xiph_ebml_lacing_and_flac_mkv() {
    // 1. Vorbis WebM with Xiph lacing (>=255 frame) and EBML lacing (positive + negative deltas)
    var webm: u8[..2048] = [];
    append_ebml_header(webm, "webm");
    let seg_sz = begin_elem4(webm, kometa::WEBM_ID_SEGMENT);

    let info_sz = begin_elem4(webm, kometa::WEBM_ID_INFO);
    push_elem_uint(webm, kometa::WEBM_ID_TIMECODE_SCALE, 1_000_000);
    end_elem4(webm, info_sz);

    let trks_sz = begin_elem4(webm, kometa::WEBM_ID_TRACKS);
    let te_sz = begin_elem4(webm, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(webm, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(webm, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(webm, kometa::WEBM_ID_CODEC_ID, "A_VORBIS");
    push_elem_uint(webm, kometa::WEBM_ID_DEFAULT_DURATION, 10_000_000);
    var vpriv: u8[..128] = [];
    append_vorbis_priv(vpriv, 16);
    push_elem_bytes(webm, kometa::WEBM_ID_CODEC_PRIVATE, vpriv);
    end_elem4(webm, te_sz);
    end_elem4(webm, trks_sz);

    // Cluster 0: Xiph laced SimpleBlock (3 frames: 260B, 5B, 4B)
    let cl0_sz = begin_elem4(webm, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(webm, kometa::WEBM_ID_TIMECODE, 0);
    var xb: u8[..512] = [];
    append_block_hdr(xb, 1, 0, 0x02); // Xiph lacing (01 << 1)
    xb.push(2); // 3 frames
    push_xiph_len(xb, 260);
    push_xiph_len(xb, 5);
    for i in 0..260 { xb.push(0x41); }
    xb.append("MID_5");
    xb.append("LAST");
    push_elem_bytes(webm, kometa::WEBM_ID_SIMPLE_BLOCK, xb);
    end_elem4(webm, cl0_sz);

    // Cluster 1: EBML laced SimpleBlock (3 frames: 150B, 20B (delta=-130, 2-byte!), 7B (delta=-13 -> actually implicit last=7B!))
    // Use 4 frames to test both negative 2-byte delta and positive 2-byte delta: [150, 20, 140, 7]
    let cl1_sz = begin_elem4(webm, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(webm, kometa::WEBM_ID_TIMECODE, 50);
    var eb: u8[..512] = [];
    append_block_hdr(eb, 1, 0, 0x06); // EBML lacing (11 << 1)
    eb.push(3); // 4 frames
    push_vint_u64(eb, 150);
    push_vint_s64(eb, -130); // 150 + (-130) = 20
    push_vint_s64(eb, 120);  // 20 + 120 = 140
    for i in 0..150 { eb.push(0x50); }
    for i in 0..20 { eb.push(0x51); }
    for i in 0..140 { eb.push(0x52); }
    eb.append("END_7BY");
    push_elem_bytes(webm, kometa::WEBM_ID_SIMPLE_BLOCK, eb);
    end_elem4(webm, cl1_sz);
    end_elem4(webm, seg_sz);

    let vinfo, vst = kometa::webm_parse(webm);
    assert(vst.ok() && vinfo.audio.codec == kometa::WebmAudioCodec.Vorbis);
    assert(vinfo.audio.sample_rate == 44100 && vinfo.audio.channels == 2);
    let vp0, vok0 = kometa::vorbis_header_packet(vinfo.audio.codec_private_bytes(webm), 0);
    assert(vok0 && vp0.len == 30);

    var vcur, ok_vc = kometa::webm_open_clusters(webm, vinfo);
    assert(ok_vc);

    let x0, sx0 = vcur.next(webm);
    assert(sx0.ok() && x0.data.len() == 260 && x0.lacing == kometa::WebmLacing.Xiph && x0.frame_count == 3);
    let x1, sx1 = vcur.next(webm);
    assert(sx1.ok() && x1.slice(webm) == "MID_5" && x1.frame_index == 1 && x1.time_ns == 10_000_000);
    let x2, sx2 = vcur.next(webm);
    assert(sx2.ok() && x2.slice(webm) == "LAST" && x2.frame_index == 2 && x2.time_ns == 20_000_000);

    let e0, se0 = vcur.next(webm);
    assert(se0.ok() && e0.data.len() == 150 && e0.lacing == kometa::WebmLacing.Ebml && e0.time_ns == 50_000_000);
    let e1, se1 = vcur.next(webm);
    assert(se1.ok() && e1.data.len() == 20 && e1.slice(webm)[0] == 0x51);
    let e2, se2 = vcur.next(webm);
    assert(se2.ok() && e2.data.len() == 140 && e2.slice(webm)[0] == 0x52);
    let e3, se3 = vcur.next(webm);
    assert(se3.ok() && e3.slice(webm) == "END_7BY");
    let _, se4 = vcur.next(webm);
    assert(se4 == kometa::WebmStatus.End);

    // Seek without Cues
    assert(kometa::webm_seek_time_ns(vcur, webm, vinfo, 65_000_000));
    let ks, sks = vcur.next(webm);
    assert(sks.ok() && ks.data.len() == 20 && ks.time_ns == 60_000_000);

    // 2. Matroska A_FLAC ("fLaC" + block hdr + 34B STREAMINFO)
    var mkv: u8[..512] = [];
    append_ebml_header(mkv, "matroska");
    let mseg = begin_elem4(mkv, kometa::WEBM_ID_SEGMENT);
    let mtrks = begin_elem4(mkv, kometa::WEBM_ID_TRACKS);
    let mte = begin_elem4(mkv, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(mkv, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(mkv, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(mkv, kometa::WEBM_ID_CODEC_ID, "A_FLAC");
    var fpriv: u8[..64] = [];
    fpriv.append("fLaC");
    fpriv.push(0x80); // last=1, type=0 (STREAMINFO)
    fpriv.push(0);
    fpriv.push(0);
    fpriv.push(34);
    append_flac_streaminfo_bytes(fpriv, 44100, 2, 24);
    push_elem_bytes(mkv, kometa::WEBM_ID_CODEC_PRIVATE, fpriv);
    end_elem4(mkv, mte);
    end_elem4(mkv, mtrks);
    let mcl = begin_elem4(mkv, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(mkv, kometa::WEBM_ID_TIMECODE, 0);
    var fb: u8[..32] = [];
    append_block_hdr(fb, 1, 0, 0x80);
    fb.append("FLAC_FRAME");
    push_elem_bytes(mkv, kometa::WEBM_ID_SIMPLE_BLOCK, fb);
    end_elem4(mkv, mcl);
    end_elem4(mkv, mseg);

    let minfo, mst = kometa::webm_parse(mkv);
    assert(mst.ok() && minfo.doc_type == kometa::WebmDocType.Matroska);
    assert(minfo.audio.codec == kometa::WebmAudioCodec.Flac);
    assert(minfo.audio.sample_rate == 44100 && minfo.audio.channels == 2 && minfo.audio.bit_depth == 24);
    assert(minfo.audio.flac_streaminfo_bytes(mkv).len == 34);
    var mcur, ok_mc = kometa::webm_open_clusters(mkv, minfo);
    assert(ok_mc);
    let mf0, smf0 = mcur.next(mkv);
    assert(smf0.ok() && mf0.slice(mkv) == "FLAC_FRAME");
}

fn test_streaming_unknown_size_rollback_and_corrupt() {
    // Unknown-size Segment (0x01FFFFFFFFFFFFFF) + unknown-size Cluster 0 + Cluster 1
    var stream: u8[..512] = [];
    append_ebml_header(stream, "webm");
    push_id(stream, kometa::WEBM_ID_SEGMENT);
    push_be_u64(stream, 0x01FF_FFFF_FFFF_FFFF); // 8-byte unknown size VINT

    let trks = begin_elem4(stream, kometa::WEBM_ID_TRACKS);
    let te = begin_elem4(stream, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(stream, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(stream, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(stream, kometa::WEBM_ID_CODEC_ID, "A_OPUS");
    var ohead: u8[..32] = [];
    append_opus_head(ohead, 1, 0, 48000);
    push_elem_bytes(stream, kometa::WEBM_ID_CODEC_PRIVATE, ohead);
    end_elem4(stream, te);
    end_elem4(stream, trks);

    // Unknown-size Cluster 0
    push_id(stream, kometa::WEBM_ID_CLUSTER);
    push_be_u64(stream, 0x01FF_FFFF_FFFF_FFFF);
    push_elem_uint(stream, kometa::WEBM_ID_TIMECODE, 0);
    var b0: u8[..16] = [];
    append_block_hdr(b0, 1, 0, 0x80);
    b0.append("STR0");
    push_elem_bytes(stream, kometa::WEBM_ID_SIMPLE_BLOCK, b0);

    let split_off = stream.len;
    // Cluster 1
    let cl1 = begin_elem4(stream, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(stream, kometa::WEBM_ID_TIMECODE, 20);
    var b1: u8[..16] = [];
    append_block_hdr(b1, 1, 0, 0x80);
    b1.append("STR1");
    push_elem_bytes(stream, kometa::WEBM_ID_SIMPLE_BLOCK, b1);
    end_elem4(stream, cl1);

    // Truncated stream inside Cluster 1's SimpleBlock
    let part = stream[0..stream.len - 2];
    let pinfo, pst = kometa::webm_parse(part);
    assert(pst.ok() && pinfo.segment_unknown_size && pinfo.audio.channels == 1);
    var pcur, ok_pc = kometa::webm_open_clusters(part, pinfo);
    assert(ok_pc);

    let r0, sr0 = pcur.next(part);
    assert(sr0.ok() && r0.slice(part) == "STR0");
    let snap = pcur;
    let _, sr1 = pcur.next(part);
    assert(sr1 == kometa::WebmStatus.NeedMore);
    assert(pcur.scan_pos == snap.scan_pos && pcur.in_cluster == snap.in_cluster);

    // Retry with complete buffer recovers cleanly
    let r1, sr1_ok = pcur.next(stream);
    assert(sr1_ok.ok() && r1.slice(stream) == "STR1" && r1.time_ns == 20_000_000);
    let _, sr2 = pcur.next(stream);
    assert(sr2 == kometa::WebmStatus.End);

    // Standalone Cluster fragment cursor (MSE)
    var fcur, ok_fc = kometa::webm_open_cluster_fragment(stream[split_off..], pinfo.audio, 1_000_000);
    assert(ok_fc);
    let fr0, sfr0 = fcur.next(stream[split_off..]);
    assert(sfr0.ok() && fr0.slice(stream[split_off..]) == "STR1");

    // Corrupt fixed-lacing (odd byte count for 2 frames) rolls back cursor cleanly
    var bad_lace: u8[..256] = [];
    append_ebml_header(bad_lace, "webm");
    let bseg = begin_elem4(bad_lace, kometa::WEBM_ID_SEGMENT);
    let btrks = begin_elem4(bad_lace, kometa::WEBM_ID_TRACKS);
    let bte = begin_elem4(bad_lace, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(bad_lace, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(bad_lace, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(bad_lace, kometa::WEBM_ID_CODEC_ID, "A_OPUS");
    end_elem4(bad_lace, bte);
    end_elem4(bad_lace, btrks);
    let bcl = begin_elem4(bad_lace, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(bad_lace, kometa::WEBM_ID_TIMECODE, 0);
    var bb: u8[..16] = [];
    append_block_hdr(bb, 1, 0, 0x84); // fixed lacing
    bb.push(1); // 2 frames
    bb.append("ODD"); // 3 bytes cannot split into 2 equal frames!
    push_elem_bytes(bad_lace, kometa::WEBM_ID_SIMPLE_BLOCK, bb);
    end_elem4(bad_lace, bcl);
    end_elem4(bad_lace, bseg);

    let binfo, bst = kometa::webm_parse(bad_lace);
    assert(bst.ok());
    var bcur, ok_bc = kometa::webm_open_clusters(bad_lace, binfo);
    assert(ok_bc);
    let bsnap = bcur;
    let _, sbad = bcur.next(bad_lace);
    assert(sbad == kometa::WebmStatus.Invalid);
    assert(bcur.scan_pos == bsnap.scan_pos && !bcur.in_block);
}

fn build_tc_test_webm<B>(out: B&, scale_ns: u64, cluster_tc: u64, rel_tc: i16) {
    append_ebml_header(out, "webm");
    let seg = begin_elem4(out, kometa::WEBM_ID_SEGMENT);
    let info = begin_elem4(out, kometa::WEBM_ID_INFO);
    push_elem_uint(out, kometa::WEBM_ID_TIMECODE_SCALE, scale_ns);
    end_elem4(out, info);
    let trks = begin_elem4(out, kometa::WEBM_ID_TRACKS);
    let te = begin_elem4(out, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(out, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(out, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(out, kometa::WEBM_ID_CODEC_ID, "A_OPUS");
    end_elem4(out, te);
    end_elem4(out, trks);
    let cl = begin_elem4(out, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(out, kometa::WEBM_ID_TIMECODE, cluster_tc);
    var blk: u8[..16] = [];
    append_block_hdr(blk, 1, rel_tc, 0x80);
    blk.append("TC");
    push_elem_bytes(out, kometa::WEBM_ID_SIMPLE_BLOCK, blk);
    end_elem4(out, cl);
    end_elem4(out, seg);
}

fn test_timecode_overflow_and_bounds() {
    // 1. Timecode == WEBM_MAX_I64_U64 + rel_tc == +1 must NOT overflow signed i64 under -O0 --debug!
    var max_i64_ok: u8[..256] = [];
    build_tc_test_webm(max_i64_ok, 1, 0x7FFF_FFFF_FFFF_FFFF, 1);
    let i1, st1 = kometa::webm_parse(max_i64_ok);
    assert(st1.ok());
    var c1, ok1 = kometa::webm_open_clusters(max_i64_ok, i1);
    assert(ok1);
    let s1, ss1 = c1.next(max_i64_ok);
    assert(ss1.ok() && s1.time_ns == 0x8000_0000_0000_0000);

    // 2. Timecode == 5 + rel_tc == -10 clamps cleanly to 0; Timecode == 0x7FFF_FFFF_FFFF_FFFF + (-10) -> 0x7FFF_FFFF_FFFF_FFF5
    var clamp_zero: u8[..256] = [];
    build_tc_test_webm(clamp_zero, 1, 5, -10);
    let i2, _ = kometa::webm_parse(clamp_zero);
    var c2, _ = kometa::webm_open_clusters(clamp_zero, i2);
    let s2, ss2 = c2.next(clamp_zero);
    assert(ss2.ok() && s2.time_ns == 0);

    // 3. u64::MAX + rel_tc == +1 -> rejected cleanly as Invalid (and cursor rolled back)
    var ovf_add: u8[..256] = [];
    build_tc_test_webm(ovf_add, 1, 0xFFFF_FFFF_FFFF_FFFF, 1);
    let i3, _ = kometa::webm_parse(ovf_add);
    var c3, _ = kometa::webm_open_clusters(ovf_add, i3);
    let snap3 = c3;
    let _, ss3 = c3.next(ovf_add);
    assert(ss3 == kometa::WebmStatus.Invalid && c3.scan_pos == snap3.scan_pos);

    // 4. ticks * scale_ns u64 overflow -> rejected cleanly as Invalid
    var ovf_mul: u8[..256] = [];
    build_tc_test_webm(ovf_mul, 2, 0x7FFF_FFFF_FFFF_FFFF, 1);
    let i4, _ = kometa::webm_parse(ovf_mul);
    var c4, _ = kometa::webm_open_clusters(ovf_mul, i4);
    let _, ss4 = c4.next(ovf_mul);
    assert(ss4 == kometa::WebmStatus.Invalid);
}

fn main() {
    test_ebml_vints_probe_and_vorbis_xiph();
    test_opus_webm_clusters_cues_and_seek();
    test_vorbis_xiph_ebml_lacing_and_flac_mkv();
    test_streaming_unknown_size_rollback_and_corrupt();
    test_timecode_overflow_and_bounds();
    print("webm tests ok\n");
}
