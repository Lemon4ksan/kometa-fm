// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: mp4 tests ok
import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

fn push_be_u16<B>(out: B&, v: u16) {
    assert(out.len + 2 <= out.cap);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_be_u32<B>(out: B&, v: u32) {
    assert(out.len + 4 <= out.cap);
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_be_u64<B>(out: B&, v: u64) {
    assert(out.len + 8 <= out.cap);
    out.push(((v >> 56) & 0xFF) as! u8);
    out.push(((v >> 48) & 0xFF) as! u8);
    out.push(((v >> 40) & 0xFF) as! u8);
    out.push(((v >> 32) & 0xFF) as! u8);
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn patch_be_u32<B>(out: B&, pos: i64, v: u32) {
    out[pos] = ((v >> 24) & 0xFF) as! u8;
    out[pos + 1] = ((v >> 16) & 0xFF) as! u8;
    out[pos + 2] = ((v >> 8) & 0xFF) as! u8;
    out[pos + 3] = (v & 0xFF) as! u8;
}

fn begin_box<B>(out: B&, tag: const u8[:]) -> i64 {
    let start = out.len;
    assert(tag.len == 4);
    push_be_u32(out, 0);
    out.append(tag);
    return start;
}

fn end_box<B>(out: B&, start: i64) {
    let sz: u32 = (out.len - start) as! u32;
    patch_be_u32(out, start, sz);
}

fn append_fullbox_hdr<B>(out: B&, ver: u8, flags: u32) {
    out.push(ver);
    out.push(((flags >> 16) & 0xFF) as! u8);
    out.push(((flags >> 8) & 0xFF) as! u8);
    out.push((flags & 0xFF) as! u8);
}

fn append_ftyp<B>(out: B&, box_tag: const u8[:], major: const u8[:], minor: u32, compat: const u8[:]) {
    let b = begin_box(out, box_tag);
    out.append(major);
    push_be_u32(out, minor);
    out.append(compat);
    end_box(out, b);
}

fn append_mvhd_v0<B>(out: B&, timescale: u32, duration: u32) {
    let b = begin_box(out, "mvhd");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u32(out, timescale);
    push_be_u32(out, duration);
    for i in 0..80 {
        out.push(0);
    }
    end_box(out, b);
}

fn append_tkhd_v0<B>(out: B&, track_id: u32, duration: u32) {
    let b = begin_box(out, "tkhd");
    append_fullbox_hdr(out, 0, 7);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u32(out, track_id);
    push_be_u32(out, 0);
    push_be_u32(out, duration);
    for i in 0..60 {
        out.push(0);
    }
    end_box(out, b);
}

fn append_mdhd_v0<B>(out: B&, timescale: u32, duration: u32) {
    let b = begin_box(out, "mdhd");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u32(out, timescale);
    push_be_u32(out, duration);
    push_be_u16(out, 0x55C4);
    push_be_u16(out, 0);
    end_box(out, b);
}

fn append_hdlr<B>(out: B&, handler: const u8[:], name: const u8[:]) {
    let b = begin_box(out, "hdlr");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    out.append(handler);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    out.append(name);
    out.push(0);
    end_box(out, b);
}

fn append_esds<B>(out: B&, oti: u8, max_br: u32, avg_br: u32, asc: const u8[:]) {
    let b = begin_box(out, "esds");
    append_fullbox_hdr(out, 0, 0);

    let dec_spec_len = 2 + asc.len;
    let dec_cfg_len = 2 + 13 + dec_spec_len;
    let sl_cfg_len = 3;
    let es_len = 3 + dec_cfg_len + sl_cfg_len;

    // ES_Descriptor (0x03)
    out.push(0x03);
    out.push(es_len as! u8);
    push_be_u16(out, 1);
    out.push(0);

    // DecoderConfigDescriptor (0x04)
    out.push(0x04);
    out.push((13 + dec_spec_len) as! u8);
    out.push(oti);
    out.push(0x15); // streamType=5 (audio), upstream=0, reserved=1
    out.push(0);
    out.push(0x18);
    out.push(0);
    push_be_u32(out, max_br);
    push_be_u32(out, avg_br);

    // DecoderSpecificInfo (0x05)
    out.push(0x05);
    out.push(asc.len as! u8);
    out.append(asc);

    // SLConfigDescriptor (0x06)
    out.push(0x06);
    out.push(0x01);
    out.push(0x02);
    end_box(out, b);
}

fn append_mp4a_v0<B>(out: B&, channels: u16, sr_hz: u32, asc: const u8[:]) {
    let b = begin_box(out, "mp4a");
    for i in 0..6 { out.push(0); }
    push_be_u16(out, 1); // data_reference_index
    push_be_u16(out, 0); // version = 0
    push_be_u16(out, 0);
    push_be_u32(out, 0);
    push_be_u16(out, channels);
    push_be_u16(out, 16);
    push_be_u16(out, 0);
    push_be_u16(out, 0);
    push_be_u32(out, sr_hz << 16);
    append_esds(out, 0x40, 128000, 96000, asc);
    end_box(out, b);
}

fn append_stsd_mp4a<B>(out: B&, channels: u16, sr_hz: u32, asc: const u8[:]) {
    let b = begin_box(out, "stsd");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    append_mp4a_v0(out, channels, sr_hz, asc);
    end_box(out, b);
}

fn test_box_headers_and_ftyp() {
    assert(kometa::mp4_fourcc("ftyp") == kometa::MP4_BOX_FTYP);
    assert(kometa::mp4_fourcc("bad") == 0);

    // Standard ftyp + largesize free + uuid + trailing size==0 mdat
    var buf: u8[..256] = [];
    append_ftyp(buf, "ftyp", "M4A ", 512, "isommp42");

    // 64-bit largesize box (`free`, total 20 bytes)
    push_be_u32(buf, 1);
    buf.append("free");
    push_be_u64(buf, 20);
    buf.append("ABCD");

    // `uuid` box (total 8 + 16 + 3 = 27 bytes)
    push_be_u32(buf, 27);
    buf.append("uuid");
    for i in 0..16 {
        buf.push(i as! u8);
    }
    buf.append("xyz");

    // Trailing `mdat` with size == 0 extending to EOF
    push_be_u32(buf, 0);
    buf.append("mdat");
    buf.append("PAYLOAD");

    assert(kometa::mp4_probe(buf));

    let b0, st0 = kometa::mp4_next_box(buf, 0, buf.len, true);
    assert(st0.ok());
    assert(b0.box_type == kometa::MP4_BOX_FTYP);
    assert(!b0.is_large && !b0.has_uuid);
    let ftyp, ok_ftyp = kometa::mp4_parse_ftyp_box(buf, b0);
    assert(ok_ftyp && ftyp.valid && !ftyp.is_segment);
    assert(ftyp.major_brand == kometa::MP4_BRAND_M4A);
    assert(ftyp.minor_version == 512);
    assert(ftyp.has_brand(buf, kometa::MP4_BRAND_M4A));
    assert(ftyp.has_brand(buf, kometa::MP4_BRAND_ISOM));
    assert(ftyp.has_brand(buf, kometa::MP4_BRAND_MP42));
    assert(!ftyp.has_brand(buf, kometa::MP4_BRAND_QT));

    let b1, st1 = kometa::mp4_next_box(buf, b0.end, buf.len, true);
    assert(st1.ok());
    assert(b1.box_type == kometa::MP4_BOX_FREE);
    assert(b1.is_large);
    assert(b1.payload(buf) == "ABCD");

    let b2, st2 = kometa::mp4_next_box(buf, b1.end, buf.len, true);
    assert(st2.ok());
    assert(b2.box_type == kometa::MP4_BOX_UUID);
    assert(b2.has_uuid);
    assert(b2.payload(buf) == "xyz");

    let b3, st3 = kometa::mp4_next_box(buf, b2.end, buf.len, true);
    assert(st3.ok());
    assert(b3.box_type == kometa::MP4_BOX_MDAT);
    assert(b3.payload(buf) == "PAYLOAD");

    let _, st4 = kometa::mp4_next_box(buf, b3.end, buf.len, true);
    assert(st4 == kometa::Mp4Status.End);

    // Non-MP4 probe rejections
    assert(!kometa::mp4_probe("RIFF\x00\x00\x00\x00WAVE"));
    assert(!kometa::mp4_probe("ID3\x04\x00\x00"));
    assert(!kometa::mp4_probe(""));

    // Invalid size cases
    let bad_small: u8[8] = [0, 0, 0, 5, 'f', 'r', 'e', 'e'];
    let _, st_small = kometa::mp4_next_box(bad_small, 0, bad_small.len, true);
    assert(st_small == kometa::Mp4Status.Invalid);

    let bad_zero_type: u8[8] = [0, 0, 0, 8, 0, 0, 0, 0];
    let _, st_zt = kometa::mp4_next_box(bad_zero_type, 0, bad_zero_type.len, true);
    assert(st_zt == kometa::Mp4Status.Invalid);

    let bad_large: u8[16] = [0, 0, 0, 1, 'm', 'd', 'a', 't', 0, 0, 0, 0, 0, 0, 0, 12];
    let _, st_lg = kometa::mp4_next_box(bad_large, 0, bad_large.len, true);
    assert(st_lg == kometa::Mp4Status.Invalid);

    // Child container size == 0 or overflow -> Invalid (not NeedMore)
    let child_zero: u8[8] = [0, 0, 0, 0, 'm', 'd', 'a', 't'];
    let _, st_cz = kometa::mp4_next_box(child_zero, 0, child_zero.len, false);
    assert(st_cz == kometa::Mp4Status.Invalid);

    let trunc_top: u8[12] = [0, 0, 0, 24, 'f', 't', 'y', 'p', 'i', 's', 'o', 'm'];
    let _, st_tr = kometa::mp4_next_box(trunc_top, 0, trunc_top.len, true);
    assert(st_tr == kometa::Mp4Status.NeedMore);
}

fn test_asc_and_esds_variants() {
    // 1. AAC-LC 44100 Hz stereo
    let asc_44k: u8[2] = [0x12, 0x10];
    let a1, ok1 = kometa::mp4_parse_asc(asc_44k);
    assert(ok1 && a1.valid);
    assert(a1.object_type == 2);
    assert(a1.sampling_freq_index == 4);
    assert(a1.sample_rate == 44100);
    assert(a1.channel_config == 2);
    assert(a1.channels == 2);
    assert(a1.frame_length_flag == 0);
    assert(a1.bytes() == asc_44k);

    // 2. AAC-LC 48000 Hz stereo
    let asc_48k: u8[2] = [0x11, 0x90];
    let a2, ok2 = kometa::mp4_parse_asc(asc_48k);
    assert(ok2 && a2.sample_rate == 48000 && a2.channels == 2);

    // 3. AAC-LC 44100 Hz mono 960-sample frame
    let asc_mono: u8[2] = [0x12, 0x0C];
    let a3, ok3 = kometa::mp4_parse_asc(asc_mono);
    assert(ok3 && a3.sample_rate == 44100 && a3.channels == 1 && a3.frame_length_flag == 1);

    // 4. Explicit 24-bit sample rate (AOT=2, sr_idx=15, sr=36000, ch=2)
    // bits: 00010 1111 00000000_10001100_10100000 0010 000
    let asc_exp: u8[5] = [0x17, 0x80, 0x46, 0x50, 0x10];
    let a4, ok4 = kometa::mp4_parse_asc(asc_exp);
    assert(ok4 && a4.sampling_freq_index == 15 && a4.sample_rate == 36000 && a4.channels == 2);

    // 5. Explicit SBR (AOT=5, core sr_idx=7 -> 22050, ch=2, ext_sr_idx=4 -> 44100, core AOT=2)
    // bits: 00101 0111 0010 0100 00010 000
    let asc_sbr: u8[3] = [0x2B, 0x92, 0x08];
    let a5, ok5 = kometa::mp4_parse_asc(asc_sbr);
    assert(ok5 && a5.object_type == 5 && a5.sample_rate == 44100 && a5.channels == 2);

    // 6. Extended AOT=32 (31 + 0)
    // bits: 11111 000000 0011 0010 000
    let asc_ext_aot: u8[3] = [0xF8, 0x06, 0x40];
    let a6, ok6 = kometa::mp4_parse_asc(asc_ext_aot);
    assert(ok6 && a6.object_type == 32 && a6.sample_rate == 48000 && a6.channels == 2);

    // Invalid ASCs
    let short_asc: u8[1] = [0x12];
    let _, bad1 = kometa::mp4_parse_asc(short_asc);
    assert(!bad1);
    let bad_sr_asc: u8[2] = [0x16, 0x90]; // sr_idx = 13 (reserved)
    let _, bad2 = kometa::mp4_parse_asc(bad_sr_asc);
    assert(!bad2);
    let bad_ch_asc: u8[2] = [0x12, 0x40]; // ch_cfg = 8 (reserved)
    let _, bad3 = kometa::mp4_parse_asc(bad_ch_asc);
    assert(!bad3);

    // QuickTime mp4a v1 + wave wrapper + multi-byte expandable esds + optional ES flags
    var qt_stsd: u8[..256] = [];
    let stsd_b = begin_box(qt_stsd, "stsd");
    append_fullbox_hdr(qt_stsd, 0, 0);
    push_be_u32(qt_stsd, 1);
    let mp4a_b = begin_box(qt_stsd, "mp4a");
    for i in 0..6 { qt_stsd.push(0); }
    push_be_u16(qt_stsd, 1);
    push_be_u16(qt_stsd, 1); // version = 1
    push_be_u16(qt_stsd, 0);
    push_be_u32(qt_stsd, 0);
    push_be_u16(qt_stsd, 2);
    push_be_u16(qt_stsd, 16);
    push_be_u16(qt_stsd, 0);
    push_be_u16(qt_stsd, 0);
    push_be_u32(qt_stsd, 48000 << 16);
    for i in 0..16 { qt_stsd.push(0); } // v1 extra fields

    let wave_b = begin_box(qt_stsd, "wave");
    let frma_b = begin_box(qt_stsd, "frma");
    qt_stsd.append("mp4a");
    end_box(qt_stsd, frma_b);

    let esds_b = begin_box(qt_stsd, "esds");
    append_fullbox_hdr(qt_stsd, 0, 0);
    // ES_Descriptor with 2-byte expandable length and streamDep+URL+OCR flags
    qt_stsd.push(0x03);
    qt_stsd.push(0x80);
    qt_stsd.push(29);
    push_be_u16(qt_stsd, 1);
    qt_stsd.push(0xE0); // streamDep + URL + OCR
    push_be_u16(qt_stsd, 99);
    qt_stsd.push(2);
    qt_stsd.append("ab");
    push_be_u16(qt_stsd, 77);
    qt_stsd.push(0x04);
    qt_stsd.push(17);
    qt_stsd.push(0x40);
    qt_stsd.push(0x15);
    qt_stsd.push(0);
    qt_stsd.push(0);
    qt_stsd.push(0);
    push_be_u32(qt_stsd, 192000);
    push_be_u32(qt_stsd, 128000);
    qt_stsd.push(0x05);
    qt_stsd.push(2);
    qt_stsd.append(asc_48k);
    end_box(qt_stsd, esds_b);
    end_box(qt_stsd, wave_b);
    end_box(qt_stsd, mp4a_b);
    end_box(qt_stsd, stsd_b);

    let stsd_box, st_qt = kometa::mp4_next_box(qt_stsd, 0, qt_stsd.len, true);
    assert(st_qt.ok());
    var qt_trk = kometa::Mp4AudioTrack { found: true, .. };
    assert(kometa::mp4_parse_stsd(qt_stsd, stsd_box, qt_trk));
    assert(qt_trk.is_aac());
    assert(qt_trk.sample_rate == 48000 && qt_trk.channels == 2);
    assert(qt_trk.avg_bitrate == 128000 && qt_trk.max_bitrate == 192000);

    // QuickTime mp4a v2 (64-byte header + IEEE 754 f64 48000.0 Hz)
    var v2_stsd: u8[..160] = [];
    let v2_b = begin_box(v2_stsd, "stsd");
    append_fullbox_hdr(v2_stsd, 0, 0);
    push_be_u32(v2_stsd, 1);
    let m2_b = begin_box(v2_stsd, "mp4a");
    for i in 0..6 { v2_stsd.push(0); }
    push_be_u16(v2_stsd, 1);
    push_be_u16(v2_stsd, 2); // version = 2
    push_be_u16(v2_stsd, 0);
    push_be_u32(v2_stsd, 0);
    for i in 0..16 { v2_stsd.push(0); } // padding up to +32
    push_be_u64(v2_stsd, 0x40E7_7000_0000_0000); // 48000.0 f64 BE
    push_be_u32(v2_stsd, 2); // channels
    for i in 0..20 { v2_stsd.push(0); }
    append_esds(v2_stsd, 0x40, 128000, 128000, asc_48k);
    end_box(v2_stsd, m2_b);
    end_box(v2_stsd, v2_b);

    let v2_box, st_v2 = kometa::mp4_next_box(v2_stsd, 0, v2_stsd.len, true);
    assert(st_v2.ok());
    var v2_trk = kometa::Mp4AudioTrack { found: true, .. };
    assert(kometa::mp4_parse_stsd(v2_stsd, v2_box, v2_trk));
    assert(v2_trk.sample_rate == 48000 && v2_trk.channels == 2);

    // esds transactional rollback on invalid ASC
    var bad_esds: u8[..64] = [];
    append_esds(bad_esds, 0x40, 96000, 64000, short_asc);
    let bad_esds_box, st_be = kometa::mp4_next_box(bad_esds, 0, bad_esds.len, true);
    assert(st_be.ok());
    var rb_trk = kometa::Mp4AudioTrack { avg_bitrate: 55555, found: true, .. };
    assert(!kometa::mp4_parse_esds_box(bad_esds, bad_esds_box, rb_trk));
    assert(rb_trk.avg_bitrate == 55555);
}

fn test_regular_m4a_faststart_and_non_faststart() {
    // Fixture A: ftyp + free + moov (mvhd, video trak skipped, audio trak, udta/meta skipped) + mdat
    var m4a: u8[..2048] = [];
    append_ftyp(m4a, "ftyp", "M4A ", 0, "isomM4A mp42");
    let free_b = begin_box(m4a, "free");
    m4a.append("PAD!");
    end_box(m4a, free_b);

    let moov_b = begin_box(m4a, "moov");
    append_mvhd_v0(m4a, 1000, 58);

    // Video track (must be skipped safely)
    let v_trak = begin_box(m4a, "trak");
    append_tkhd_v0(m4a, 1, 58);
    let v_mdia = begin_box(m4a, "mdia");
    append_mdhd_v0(m4a, 90000, 5220);
    append_hdlr(m4a, "vide", "VideoHandler");
    let v_minf = begin_box(m4a, "minf");
    let v_stbl = begin_box(m4a, "stbl");
    end_box(m4a, v_stbl);
    end_box(m4a, v_minf);
    end_box(m4a, v_mdia);
    end_box(m4a, v_trak);

    // Audio track (track 2)
    let a_trak = begin_box(m4a, "trak");
    append_tkhd_v0(m4a, 2, 58);
    let a_mdia = begin_box(m4a, "mdia");
    append_mdhd_v0(m4a, 44100, 2560);
    append_hdlr(m4a, "soun", "SoundHandler");
    let a_minf = begin_box(m4a, "minf");
    let smhd_b = begin_box(m4a, "smhd");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 0);
    end_box(m4a, smhd_b);
    let a_stbl = begin_box(m4a, "stbl");
    let asc: u8[2] = [0x12, 0x10];
    append_stsd_mp4a(m4a, 2, 44100, asc);

    // stts: (2 samples @ 1024), (1 sample @ 512)
    let stts_b = begin_box(m4a, "stts");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 2);
    push_be_u32(m4a, 2);
    push_be_u32(m4a, 1024);
    push_be_u32(m4a, 1);
    push_be_u32(m4a, 512);
    end_box(m4a, stts_b);

    // stsc: chunk 1 -> 2 samples, chunk 2 -> 1 sample
    let stsc_b = begin_box(m4a, "stsc");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 2);
    push_be_u32(m4a, 1);
    push_be_u32(m4a, 2);
    push_be_u32(m4a, 1);
    push_be_u32(m4a, 2);
    push_be_u32(m4a, 1);
    push_be_u32(m4a, 1);
    end_box(m4a, stsc_b);

    // stsz: variable sample sizes [11, 7, 9]
    let stsz_b = begin_box(m4a, "stsz");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 0);
    push_be_u32(m4a, 3);
    push_be_u32(m4a, 11);
    push_be_u32(m4a, 7);
    push_be_u32(m4a, 9);
    end_box(m4a, stsz_b);

    // stco: 2 chunks (patched after mdat offsets are known)
    let stco_b = begin_box(m4a, "stco");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 2);
    let chunk1_patch = m4a.len;
    push_be_u32(m4a, 0);
    let chunk2_patch = m4a.len;
    push_be_u32(m4a, 0);
    end_box(m4a, stco_b);

    end_box(m4a, a_stbl);
    end_box(m4a, a_minf);
    end_box(m4a, a_mdia);
    end_box(m4a, a_trak);

    let udta_b = begin_box(m4a, "udta");
    let meta_b = begin_box(m4a, "meta");
    append_fullbox_hdr(m4a, 0, 0);
    m4a.append("META");
    end_box(m4a, meta_b);
    end_box(m4a, udta_b);
    end_box(m4a, moov_b);

    // mdat with chunk 1 (11 + 7 bytes), 5-byte gap, chunk 2 (9 bytes)
    let mdat_b = begin_box(m4a, "mdat");
    let chunk1_off: u32 = m4a.len as! u32;
    m4a.append("AAC_FRAME_0"); // 11 bytes
    m4a.append("FRAME_1");     // 7 bytes
    m4a.append("GAP!!");       // 5 bytes
    let chunk2_off: u32 = m4a.len as! u32;
    m4a.append("FRAME_2_9");   // 9 bytes
    end_box(m4a, mdat_b);

    patch_be_u32(m4a, chunk1_patch, chunk1_off);
    patch_be_u32(m4a, chunk2_patch, chunk2_off);

    let info, st = kometa::mp4_parse(m4a);
    assert(st.ok());
    assert(info.has_moov && info.has_mdat && !info.has_moof);
    assert(info.movie_timescale == 1000 && info.movie_duration == 58);
    assert(info.audio.found && info.audio.is_aac());
    assert(info.audio.track_id == 2 && info.audio.timescale == 44100);
    assert(info.audio.asc.sample_rate == 44100 && info.audio.asc.channels == 2);
    assert(info.audio.asc_bytes() == asc);
    assert(info.audio.stsz_sample_count == 3);

    var cur, ok_cur = kometa::mp4_open_samples(m4a, info);
    assert(ok_cur);

    let s0, st0 = cur.next(m4a);
    assert(st0.ok() && s0.sample_idx == 0 && s0.dts == 0 && s0.duration == 1024);
    assert(s0.slice(m4a) == "AAC_FRAME_0");
    assert(s0.time_us(info.audio.timescale) == 0);

    let s1, st1 = cur.next(m4a);
    assert(st1.ok() && s1.sample_idx == 1 && s1.dts == 1024 && s1.duration == 1024);
    assert(s1.slice(m4a) == "FRAME_1");

    let s2, st2 = cur.next(m4a);
    assert(st2.ok() && s2.sample_idx == 2 && s2.dts == 2048 && s2.duration == 512);
    assert(s2.slice(m4a) == "FRAME_2_9");

    let _, st3 = cur.next(m4a);
    assert(st3 == kometa::Mp4Status.End);
    let _, st4 = cur.next(m4a);
    assert(st4 == kometa::Mp4Status.End);

    // Fixture B: non-faststart mdat BEFORE moov, v1 mvhd/tkhd/mdhd, constant stsz, co64
    var m4a2: u8[..1024] = [];
    append_ftyp(m4a2, "ftyp", "isom", 0, "isom");
    let mdat2 = begin_box(m4a2, "mdat");
    let c64_off: u64 = m4a2.len as! u64;
    m4a2.append("CONST_00");
    m4a2.append("CONST_01");
    end_box(m4a2, mdat2);

    let moov2 = begin_box(m4a2, "moov");
    let mvhd1 = begin_box(m4a2, "mvhd");
    append_fullbox_hdr(m4a2, 1, 0);
    push_be_u64(m4a2, 0);
    push_be_u64(m4a2, 0);
    push_be_u32(m4a2, 48000);
    push_be_u64(m4a2, 2048);
    for i in 0..80 { m4a2.push(0); }
    end_box(m4a2, mvhd1);

    let trk2 = begin_box(m4a2, "trak");
    let tkhd1 = begin_box(m4a2, "tkhd");
    append_fullbox_hdr(m4a2, 1, 7);
    push_be_u64(m4a2, 0);
    push_be_u64(m4a2, 0);
    push_be_u32(m4a2, 7);
    push_be_u32(m4a2, 0);
    push_be_u64(m4a2, 2048);
    for i in 0..60 { m4a2.push(0); }
    end_box(m4a2, tkhd1);

    let mdia2 = begin_box(m4a2, "mdia");
    let mdhd1 = begin_box(m4a2, "mdhd");
    append_fullbox_hdr(m4a2, 1, 0);
    push_be_u64(m4a2, 0);
    push_be_u64(m4a2, 0);
    push_be_u32(m4a2, 48000);
    push_be_u64(m4a2, 2048);
    push_be_u32(m4a2, 0);
    end_box(m4a2, mdhd1);
    append_hdlr(m4a2, "soun", "Audio");
    let minf2 = begin_box(m4a2, "minf");
    let stbl2 = begin_box(m4a2, "stbl");
    let asc2: u8[2] = [0x11, 0x90];
    append_stsd_mp4a(m4a2, 2, 48000, asc2);
    let stts2 = begin_box(m4a2, "stts");
    append_fullbox_hdr(m4a2, 0, 0);
    push_be_u32(m4a2, 1);
    push_be_u32(m4a2, 2);
    push_be_u32(m4a2, 1024);
    end_box(m4a2, stts2);
    let stsc2 = begin_box(m4a2, "stsc");
    append_fullbox_hdr(m4a2, 0, 0);
    push_be_u32(m4a2, 1);
    push_be_u32(m4a2, 1);
    push_be_u32(m4a2, 2);
    push_be_u32(m4a2, 1);
    end_box(m4a2, stsc2);
    let stsz2 = begin_box(m4a2, "stsz");
    append_fullbox_hdr(m4a2, 0, 0);
    push_be_u32(m4a2, 8); // constant sample size = 8
    push_be_u32(m4a2, 2);
    end_box(m4a2, stsz2);
    let co64_b = begin_box(m4a2, "co64");
    append_fullbox_hdr(m4a2, 0, 0);
    push_be_u32(m4a2, 1);
    push_be_u64(m4a2, c64_off);
    end_box(m4a2, co64_b);
    end_box(m4a2, stbl2);
    end_box(m4a2, minf2);
    end_box(m4a2, mdia2);
    end_box(m4a2, trk2);
    end_box(m4a2, moov2);

    let info2, st_b = kometa::mp4_parse(m4a2);
    assert(st_b.ok() && info2.audio.track_id == 7 && info2.audio.timescale == 48000);
    assert(info2.audio.stco_is_64);
    var cur2, ok_c2 = kometa::mp4_open_samples(m4a2, info2);
    assert(ok_c2);
    let f0, sf0 = cur2.next(m4a2);
    assert(sf0.ok() && f0.slice(m4a2) == "CONST_00");
    let f1, sf1 = cur2.next(m4a2);
    assert(sf1.ok() && f1.slice(m4a2) == "CONST_01");
    let _, sf2 = cur2.next(m4a2);
    assert(sf2 == kometa::Mp4Status.End);
}

fn test_stz2_compact_sizes() {
    // 4-bit stz2 with 3 samples: sizes 5, 3, 7 -> nibbles [0x53, 0x70]
    var buf: u8[..1024] = [];
    append_ftyp(buf, "ftyp", "isom", 0, "isom");
    let mdat_b = begin_box(buf, "mdat");
    let data_off: u32 = buf.len as! u32;
    buf.append("12345abc1234567");
    end_box(buf, mdat_b);

    let moov_b = begin_box(buf, "moov");
    let trk_b = begin_box(buf, "trak");
    append_tkhd_v0(buf, 1, 3072);
    let mdia_b = begin_box(buf, "mdia");
    append_mdhd_v0(buf, 44100, 3072);
    append_hdlr(buf, "soun", "Audio");
    let minf_b = begin_box(buf, "minf");
    let stbl_b = begin_box(buf, "stbl");
    let asc: u8[2] = [0x12, 0x10];
    append_stsd_mp4a(buf, 2, 44100, asc);
    let stsc_b = begin_box(buf, "stsc");
    append_fullbox_hdr(buf, 0, 0);
    push_be_u32(buf, 1);
    push_be_u32(buf, 1);
    push_be_u32(buf, 3);
    push_be_u32(buf, 1);
    end_box(buf, stsc_b);
    let stz2_b = begin_box(buf, "stz2");
    append_fullbox_hdr(buf, 0, 0);
    buf.push(0);
    buf.push(0);
    buf.push(0);
    buf.push(4); // 4-bit compact field
    push_be_u32(buf, 3);
    buf.push(0x53);
    buf.push(0x70);
    end_box(buf, stz2_b);
    let stco_b = begin_box(buf, "stco");
    append_fullbox_hdr(buf, 0, 0);
    push_be_u32(buf, 1);
    push_be_u32(buf, data_off);
    end_box(buf, stco_b);
    end_box(buf, stbl_b);
    end_box(buf, minf_b);
    end_box(buf, mdia_b);
    end_box(buf, trk_b);
    end_box(buf, moov_b);

    let info, st = kometa::mp4_parse(buf);
    assert(st.ok() && info.audio.stsz_field_size == 4);
    var cur, ok = kometa::mp4_open_samples(buf, info);
    assert(ok);
    let p0, sp0 = cur.next(buf);
    assert(sp0.ok() && p0.slice(buf) == "12345");
    let p1, sp1 = cur.next(buf);
    assert(sp1.ok() && p1.slice(buf) == "abc");
    let p2, sp2 = cur.next(buf);
    assert(sp2.ok() && p2.slice(buf) == "1234567");
    let _, sp3 = cur.next(buf);
    assert(sp3 == kometa::Mp4Status.End);
}

fn test_fragmented_hls_init_and_segments() {
    // 1. HLS init segment (`ftyp` + `moov` with `mvex`/`trex`)
    var init_seg: u8[..1024] = [];
    append_ftyp(init_seg, "ftyp", "cmfc", 0, "isomcmfc");
    let moov_b = begin_box(init_seg, "moov");
    append_mvhd_v0(init_seg, 48000, 0);
    let trk_b = begin_box(init_seg, "trak");
    append_tkhd_v0(init_seg, 1, 0);
    let mdia_b = begin_box(init_seg, "mdia");
    append_mdhd_v0(init_seg, 48000, 0);
    append_hdlr(init_seg, "soun", "Audio");
    let minf_b = begin_box(init_seg, "minf");
    let stbl_b = begin_box(init_seg, "stbl");
    let asc: u8[2] = [0x11, 0x90];
    append_stsd_mp4a(init_seg, 2, 48000, asc);
    let stts_b = begin_box(init_seg, "stts");
    append_fullbox_hdr(init_seg, 0, 0);
    push_be_u32(init_seg, 0);
    end_box(init_seg, stts_b);
    let stsc_b = begin_box(init_seg, "stsc");
    append_fullbox_hdr(init_seg, 0, 0);
    push_be_u32(init_seg, 0);
    end_box(init_seg, stsc_b);
    let stsz_b = begin_box(init_seg, "stsz");
    append_fullbox_hdr(init_seg, 0, 0);
    push_be_u32(init_seg, 0);
    push_be_u32(init_seg, 0);
    end_box(init_seg, stsz_b);
    let stco_b = begin_box(init_seg, "stco");
    append_fullbox_hdr(init_seg, 0, 0);
    push_be_u32(init_seg, 0);
    end_box(init_seg, stco_b);
    end_box(init_seg, stbl_b);
    end_box(init_seg, minf_b);
    end_box(init_seg, mdia_b);
    end_box(init_seg, trk_b);

    let mvex_b = begin_box(init_seg, "mvex");
    let trex_b = begin_box(init_seg, "trex");
    append_fullbox_hdr(init_seg, 0, 0);
    push_be_u32(init_seg, 1);          // track_id
    push_be_u32(init_seg, 1);          // default_sample_description_index
    push_be_u32(init_seg, 1024);       // default_sample_duration
    push_be_u32(init_seg, 6);          // default_sample_size
    push_be_u32(init_seg, 0x02000000); // default_sample_flags
    end_box(init_seg, trex_b);
    end_box(init_seg, mvex_b);
    end_box(init_seg, moov_b);

    let init_info, st_init = kometa::mp4_parse(init_seg);
    assert(st_init.ok() && init_info.audio.found && init_info.audio.has_trex);
    assert(init_info.audio.is_fragmented);
    assert(init_info.audio.trex_default_size == 6);
    assert(init_info.audio.trex_default_duration == 1024);
    assert(init_info.audio.asc.sample_rate == 48000);

    // Init segment has 0 samples in stbl -> open_samples succeeds and returns End
    var init_cur, ok_ic = kometa::mp4_open_samples(init_seg, init_info);
    assert(ok_ic);
    let _, st_ie = init_cur.next(init_seg);
    assert(st_ie == kometa::Mp4Status.End);

    // 2. HLS media segment: styp + sidx + moof(video traf skipped + audio traf with 2 truns) + mdat
    var seg: u8[..1024] = [];
    append_ftyp(seg, "styp", "msdh", 0, "msdhmsix");
    let sidx_b = begin_box(seg, "sidx");
    for i in 0..16 { seg.push(0); }
    end_box(seg, sidx_b);

    let moof_start = seg.len;
    let moof_b = begin_box(seg, "moof");
    let mfhd_b = begin_box(seg, "mfhd");
    append_fullbox_hdr(seg, 0, 0);
    push_be_u32(seg, 1);
    end_box(seg, mfhd_b);

    // Non-matching video traf (track_id = 99) skipped
    let vtraf = begin_box(seg, "traf");
    let vtfhd = begin_box(seg, "tfhd");
    append_fullbox_hdr(seg, 0, kometa::MP4_TFHD_DEFAULT_BASE_IS_MOOF);
    push_be_u32(seg, 99);
    end_box(seg, vtfhd);
    end_box(seg, vtraf);

    // Matching audio traf (track_id = 1)
    let atraf = begin_box(seg, "traf");
    let tfhd_b = begin_box(seg, "tfhd");
    append_fullbox_hdr(seg, 0, kometa::MP4_TFHD_DEFAULT_BASE_IS_MOOF);
    push_be_u32(seg, 1);
    end_box(seg, tfhd_b);

    let tfdt_b = begin_box(seg, "tfdt");
    append_fullbox_hdr(seg, 1, 0);
    push_be_u64(seg, 48000);
    end_box(seg, tfdt_b);

    // trun #1: data_offset + first_sample_flags, 2 samples using trex defaults (size 6, dur 1024)
    let trun1 = begin_box(seg, "trun");
    append_fullbox_hdr(seg, 0, kometa::MP4_TRUN_DATA_OFFSET | kometa::MP4_TRUN_FIRST_SAMPLE_FLAGS);
    push_be_u32(seg, 2);
    let data_off_patch = seg.len;
    push_be_u32(seg, 0);
    push_be_u32(seg, 0x01010101);
    end_box(seg, trun1);

    // trun #2: no data_offset (continues immediately), per-sample duration + size + CTO
    let trun2 = begin_box(seg, "trun");
    append_fullbox_hdr(
        seg,
        1,
        kometa::MP4_TRUN_SAMPLE_DURATION | kometa::MP4_TRUN_SAMPLE_SIZE | kometa::MP4_TRUN_SAMPLE_CTO,
    );
    push_be_u32(seg, 1);
    push_be_u32(seg, 512);
    push_be_u32(seg, 9);
    push_be_u32(seg, 0xFFFF_FE00); // -512 signed CTO
    end_box(seg, trun2);

    end_box(seg, atraf);
    end_box(seg, moof_b);

    let mdat_b = begin_box(seg, "mdat");
    let mdat_payload_off = seg.len;
    patch_be_u32(seg, data_off_patch, (mdat_payload_off - moof_start) as! u32);
    seg.append("FRAG_0");
    seg.append("FRAG_1");
    seg.append("FRAG_2_9B");
    end_box(seg, mdat_b);

    let seg_info, st_seg = kometa::mp4_parse(seg);
    assert(st_seg.ok() && seg_info.has_moof && seg_info.ftyp.is_segment);

    var fcur, ok_fc = kometa::mp4_open_fragment_cursor(seg, init_info.audio);
    assert(ok_fc);

    let x0, sx0 = fcur.next(seg);
    assert(sx0.ok() && x0.dts == 48000 && x0.duration == 1024 && x0.flags == 0x01010101);
    assert(x0.slice(seg) == "FRAG_0");

    let x1, sx1 = fcur.next(seg);
    assert(sx1.ok() && x1.dts == 49024 && x1.duration == 1024 && x1.flags == 0x02000000);
    assert(x1.slice(seg) == "FRAG_1");

    let x2, sx2 = fcur.next(seg);
    assert(sx2.ok() && x2.dts == 50048 && x2.duration == 512 && x2.pts_offset == -512);
    assert(x2.slice(seg) == "FRAG_2_9B");

    let _, sx3 = fcur.next(seg);
    assert(sx3 == kometa::Mp4Status.End);
}

fn test_corrupt_truncated_and_rollback() {
    // 1. Empty and truncated top-level inputs
    let _, st_empty = kometa::mp4_parse("");
    assert(st_empty == kometa::Mp4Status.NeedMore);

    var trunc: u8[..128] = [];
    append_ftyp(trunc, "ftyp", "isom", 0, "isom");
    push_be_u32(trunc, 100);
    trunc.append("moov");
    let _, st_tr = kometa::mp4_parse(trunc);
    assert(st_tr == kometa::Mp4Status.NeedMore);

    // 2. Corrupt stco offset pointing out of bounds rolls back cursor
    var bad_stco: u8[..512] = [];
    append_ftyp(bad_stco, "ftyp", "isom", 0, "isom");
    let moov_b = begin_box(bad_stco, "moov");
    let trk_b = begin_box(bad_stco, "trak");
    append_tkhd_v0(bad_stco, 1, 1024);
    let mdia_b = begin_box(bad_stco, "mdia");
    append_mdhd_v0(bad_stco, 44100, 1024);
    append_hdlr(bad_stco, "soun", "Audio");
    let minf_b = begin_box(bad_stco, "minf");
    let stbl_b = begin_box(bad_stco, "stbl");
    let asc: u8[2] = [0x12, 0x10];
    append_stsd_mp4a(bad_stco, 2, 44100, asc);
    let stsc_b = begin_box(bad_stco, "stsc");
    append_fullbox_hdr(bad_stco, 0, 0);
    push_be_u32(bad_stco, 1);
    push_be_u32(bad_stco, 1);
    push_be_u32(bad_stco, 1);
    push_be_u32(bad_stco, 1);
    end_box(bad_stco, stsc_b);
    let stsz_b = begin_box(bad_stco, "stsz");
    append_fullbox_hdr(bad_stco, 0, 0);
    push_be_u32(bad_stco, 16);
    push_be_u32(bad_stco, 1);
    end_box(bad_stco, stsz_b);
    let stco_b = begin_box(bad_stco, "stco");
    append_fullbox_hdr(bad_stco, 0, 0);
    push_be_u32(bad_stco, 1);
    push_be_u32(bad_stco, 99999); // OOB!
    end_box(bad_stco, stco_b);
    end_box(bad_stco, stbl_b);
    end_box(bad_stco, minf_b);
    end_box(bad_stco, mdia_b);
    end_box(bad_stco, trk_b);
    end_box(bad_stco, moov_b);

    let binfo, bst = kometa::mp4_parse(bad_stco);
    assert(bst.ok());
    var bcur, bok = kometa::mp4_open_samples(bad_stco, binfo);
    assert(bok);
    let _, bad_sample_st = bcur.next(bad_stco);
    assert(bad_sample_st == kometa::Mp4Status.Invalid);
    assert(bcur.chunk_idx == 0 && bcur.sample_idx == 0 && bcur.dts == 0);

    // 3. Streaming fragment NeedMore rollback & recovery once mdat arrives
    var frag: u8[..512] = [];
    let moof_s = frag.len;
    let moof_b = begin_box(frag, "moof");
    let traf_b = begin_box(frag, "traf");
    let tfhd_b = begin_box(frag, "tfhd");
    append_fullbox_hdr(
        frag,
        0,
        kometa::MP4_TFHD_DEFAULT_BASE_IS_MOOF | kometa::MP4_TFHD_DEFAULT_SIZE | kometa::MP4_TFHD_DEFAULT_DURATION,
    );
    push_be_u32(frag, 1);
    push_be_u32(frag, 512);
    push_be_u32(frag, 4);
    end_box(frag, tfhd_b);
    let trun_b = begin_box(frag, "trun");
    append_fullbox_hdr(frag, 0, kometa::MP4_TRUN_DATA_OFFSET);
    push_be_u32(frag, 1);
    let doff_p = frag.len;
    push_be_u32(frag, 0);
    end_box(frag, trun_b);
    end_box(frag, traf_b);
    end_box(frag, moof_b);

    let split_len = frag.len;
    let mdat_b = begin_box(frag, "mdat");
    patch_be_u32(frag, doff_p, (frag.len - moof_s) as! u32);
    frag.append("ABCD");
    end_box(frag, mdat_b);

    // Truncate inside mdat -> first sample fails Invalid/bounds & rolls back cursor
    let no_track = kometa::Mp4AudioTrack { .. };
    var fcur, fok = kometa::mp4_open_fragment_cursor(frag[..split_len + 4], no_track);
    assert(fok);
    let _, st_trunc_f = fcur.next(frag[..split_len + 4]);
    assert(st_trunc_f == kometa::Mp4Status.Invalid);
    assert(!fcur.in_moof && !fcur.in_traf && !fcur.in_trun && fcur.moof_scan_pos == 0);

    // Retry on complete buffer succeeds cleanly after rollback!
    let fs0, fst0 = fcur.next(frag);
    assert(fst0.ok() && fs0.slice(frag) == "ABCD");
    let _, fst1 = fcur.next(frag);
    assert(fst1 == kometa::Mp4Status.End);
}

fn append_empty_stbl_with_mp4a<B>(out: B&, oti: u8, channels: u16, sr_hz: u32, asc: const u8[:]) {
    let stbl_b = begin_box(out, "stbl");
    let stsd_b = begin_box(out, "stsd");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    let mp4a_b = begin_box(out, "mp4a");
    for i in 0..6 { out.push(0); }
    push_be_u16(out, 1);
    push_be_u16(out, 0);
    push_be_u16(out, 0);
    push_be_u32(out, 0);
    push_be_u16(out, channels);
    push_be_u16(out, 16);
    push_be_u16(out, 0);
    push_be_u16(out, 0);
    push_be_u32(out, sr_hz << 16);
    if oti == kometa::MP4_OTI_MPEG4_AUDIO {
        append_esds(out, oti, 128000, 96000, asc);
    } else {
        // Non-AAC MP4A (e.g. OTI 0x6B MP3) with empty DecoderConfigDescriptor
        let esds_b = begin_box(out, "esds");
        append_fullbox_hdr(out, 0, 0);
        out.push(0x03);
        out.push(18);
        push_be_u16(out, 1);
        out.push(0);
        out.push(0x04);
        out.push(13);
        out.push(oti);
        out.push(0x15);
        out.push(0);
        out.push(0);
        out.push(0);
        push_be_u32(out, 128000);
        push_be_u32(out, 128000);
        end_box(out, esds_b);
    }
    end_box(out, mp4a_b);
    end_box(out, stsd_b);
    let stts_b = begin_box(out, "stts");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    end_box(out, stts_b);
    let stsc_b = begin_box(out, "stsc");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    end_box(out, stsc_b);
    let stsz_b = begin_box(out, "stsz");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    end_box(out, stsz_b);
    let stco_b = begin_box(out, "stco");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    end_box(out, stco_b);
    end_box(out, stbl_b);
}

fn test_edge_cases_and_multi_moof() {
    // 1. Overflow-free large-DTS time_us conversion + PCE channel_config=0 ASC
    let big_sample = kometa::Mp4Sample { dts: 1_000_000_000_000_000, .. };
    assert(big_sample.time_us(48000) == 20_833_333_333_333_333);

    let pce_asc: u8[2] = [0x12, 0x00];
    let asc_pce, ok_pce = kometa::mp4_parse_asc(pce_asc);
    assert(ok_pce && asc_pce.valid && asc_pce.channel_config == 0 && asc_pce.channels == 0);

    // Malformed stsd with bogus entry_count rejected in O(1)
    var bad_stsd: u8[..32] = [];
    let bs_b = begin_box(bad_stsd, "stsd");
    append_fullbox_hdr(bad_stsd, 0, 0);
    push_be_u32(bad_stsd, 0xFFFF_FFFF);
    end_box(bad_stsd, bs_b);
    let bad_stsd_box, st_bs = kometa::mp4_next_box(bad_stsd, 0, bad_stsd.len, true);
    assert(st_bs.ok());
    var bs_trk = kometa::Mp4AudioTrack { found: true, .. };
    assert(!kometa::mp4_parse_stsd(bad_stsd, bad_stsd_box, bs_trk));

    // QuickTime wave box ending with 8-byte zero terminator
    var wave_buf: u8[..64] = [];
    let wb = begin_box(wave_buf, "wave");
    let fb = begin_box(wave_buf, "frma");
    wave_buf.append("mp4a");
    end_box(wave_buf, fb);
    push_be_u32(wave_buf, 8);
    push_be_u32(wave_buf, 0);
    end_box(wave_buf, wb);
    let wbox, st_wb = kometa::mp4_next_box(wave_buf, 0, wave_buf.len, true);
    assert(st_wb.ok());
    var wtrk = kometa::Mp4AudioTrack { .. };
    assert(kometa::mp4_scan_wave_for_esds(wave_buf, wbox.payload_start, wbox.end, wtrk));

    // 2. Multi-chunk stsc runs (chunk 1..2 -> 1 sample each, chunk 3..4 -> 2 samples each)
    //    + stts leading 0-count entry + track 1 non-AAC skipped in favor of track 2 AAC
    var buf: u8[..2048] = [];
    append_ftyp(buf, "ftyp", "M4A ", 0, "isomM4A ");
    let moov_b = begin_box(buf, "moov");
    append_mvhd_v0(buf, 1000, 100);

    let trk1 = begin_box(buf, "trak");
    append_tkhd_v0(buf, 1, 100);
    let mdia1 = begin_box(buf, "mdia");
    append_mdhd_v0(buf, 44100, 4096);
    append_hdlr(buf, "soun", "Mp3Track");
    let minf1 = begin_box(buf, "minf");
    let empty_asc: u8[0] = [];
    append_empty_stbl_with_mp4a(buf, kometa::MP4_OTI_MPEG1_AUDIO, 2, 44100, empty_asc);
    end_box(buf, minf1);
    end_box(buf, mdia1);
    end_box(buf, trk1);

    let trk2 = begin_box(buf, "trak");
    append_tkhd_v0(buf, 2, 100);
    let mdia2 = begin_box(buf, "mdia");
    append_mdhd_v0(buf, 48000, 5120);
    append_hdlr(buf, "soun", "AacTrack");
    let minf2 = begin_box(buf, "minf");
    let stbl2 = begin_box(buf, "stbl");
    let asc48: u8[2] = [0x11, 0x90];
    append_stsd_mp4a(buf, 2, 48000, asc48);

    // stts: (0, 999) skipped, (4, 1024), (2, 512)
    let stts2 = begin_box(buf, "stts");
    append_fullbox_hdr(buf, 0, 0);
    push_be_u32(buf, 3);
    push_be_u32(buf, 0);
    push_be_u32(buf, 999);
    push_be_u32(buf, 4);
    push_be_u32(buf, 1024);
    push_be_u32(buf, 2);
    push_be_u32(buf, 512);
    end_box(buf, stts2);

    // stsc: first_chunk=1 -> 1 sample (chunks 1,2), first_chunk=3 -> 2 samples (chunks 3,4)
    let stsc2 = begin_box(buf, "stsc");
    append_fullbox_hdr(buf, 0, 0);
    push_be_u32(buf, 2);
    push_be_u32(buf, 1);
    push_be_u32(buf, 1);
    push_be_u32(buf, 1);
    push_be_u32(buf, 3);
    push_be_u32(buf, 2);
    push_be_u32(buf, 1);
    end_box(buf, stsc2);

    // stsz: constant size 2 bytes x 6 samples
    let stsz2 = begin_box(buf, "stsz");
    append_fullbox_hdr(buf, 0, 0);
    push_be_u32(buf, 2);
    push_be_u32(buf, 6);
    end_box(buf, stsz2);

    // stco: 4 chunk offsets
    let stco2 = begin_box(buf, "stco");
    append_fullbox_hdr(buf, 0, 0);
    push_be_u32(buf, 4);
    let c_patch_0 = buf.len; push_be_u32(buf, 0);
    let c_patch_1 = buf.len; push_be_u32(buf, 0);
    let c_patch_2 = buf.len; push_be_u32(buf, 0);
    let c_patch_3 = buf.len; push_be_u32(buf, 0);
    end_box(buf, stco2);

    end_box(buf, stbl2);
    end_box(buf, minf2);
    end_box(buf, mdia2);
    end_box(buf, trk2);
    end_box(buf, moov_b);

    let mdat_b = begin_box(buf, "mdat");
    patch_be_u32(buf, c_patch_0, buf.len as! u32); buf.append("S0");
    buf.push(0xFF);
    patch_be_u32(buf, c_patch_1, buf.len as! u32); buf.append("S1");
    buf.push(0xFE);
    patch_be_u32(buf, c_patch_2, buf.len as! u32); buf.append("S2S3");
    patch_be_u32(buf, c_patch_3, buf.len as! u32); buf.append("S4S5");
    end_box(buf, mdat_b);

    let info, st_info = kometa::mp4_parse(buf);
    assert(st_info.ok() && info.audio.found && info.audio.track_id == 2 && info.audio.is_aac());
    var cur, ok_c = kometa::mp4_open_samples(buf, info);
    assert(ok_c);

    let tags:    const u8[:][6] = ["S0", "S1", "S2", "S3", "S4", "S5"];
    let dts_exp: u64[6]         = [0, 1024, 2048, 3072, 4096, 4608];
    let dur_exp: u32[6]         = [1024, 1024, 1024, 1024, 512, 512];
    for i in 0..6 {
        let s, st_s = cur.next(buf);
        assert(st_s.ok() && s.dts == dts_exp[i] && s.duration == dur_exp[i]);
        assert(s.slice(buf) == tags[i]);
    }
    let _, st_done = cur.next(buf);
    assert(st_done == kometa::Mp4Status.End);

    // 3. Combined init + 2 consecutive moof+mdat fragments (2nd moof omits tfdt & inherits trex)
    var fmp4: u8[..1024] = [];
    append_ftyp(fmp4, "ftyp", "iso5", 0, "iso5cmfc");
    let fmoov = begin_box(fmp4, "moov");
    append_mvhd_v0(fmp4, 48000, 0);
    let ftrk = begin_box(fmp4, "trak");
    append_tkhd_v0(fmp4, 3, 0);
    let fmdia = begin_box(fmp4, "mdia");
    append_mdhd_v0(fmp4, 48000, 0);
    append_hdlr(fmp4, "soun", "Audio");
    let fminf = begin_box(fmp4, "minf");
    append_empty_stbl_with_mp4a(fmp4, kometa::MP4_OTI_MPEG4_AUDIO, 2, 48000, asc48);
    end_box(fmp4, fminf);
    end_box(fmp4, fmdia);
    end_box(fmp4, ftrk);
    let fmvex = begin_box(fmp4, "mvex");
    let ftrex = begin_box(fmp4, "trex");
    append_fullbox_hdr(fmp4, 0, 0);
    push_be_u32(fmp4, 3);    // track_id
    push_be_u32(fmp4, 1);    // default_desc_idx
    push_be_u32(fmp4, 1024); // default_duration
    push_be_u32(fmp4, 4);    // default_size
    push_be_u32(fmp4, 0);
    end_box(fmp4, ftrex);
    end_box(fmp4, fmvex);
    end_box(fmp4, fmoov);

    // Fragment 1: tfdt=1000, trun overrides size=3
    let m1_start = fmp4.len;
    let moof1 = begin_box(fmp4, "moof");
    let traf1 = begin_box(fmp4, "traf");
    let tfhd1 = begin_box(fmp4, "tfhd");
    append_fullbox_hdr(fmp4, 0, kometa::MP4_TFHD_DEFAULT_BASE_IS_MOOF | kometa::MP4_TFHD_DEFAULT_SIZE);
    push_be_u32(fmp4, 3);
    push_be_u32(fmp4, 3);
    end_box(fmp4, tfhd1);
    let tfdt1 = begin_box(fmp4, "tfdt");
    append_fullbox_hdr(fmp4, 0, 0);
    push_be_u32(fmp4, 1000);
    end_box(fmp4, tfdt1);
    let trun1 = begin_box(fmp4, "trun");
    append_fullbox_hdr(fmp4, 0, kometa::MP4_TRUN_DATA_OFFSET);
    push_be_u32(fmp4, 1);
    let p1 = fmp4.len; push_be_u32(fmp4, 0);
    end_box(fmp4, trun1);
    end_box(fmp4, traf1);
    end_box(fmp4, moof1);
    let mdat1 = begin_box(fmp4, "mdat");
    patch_be_u32(fmp4, p1, (fmp4.len - m1_start) as! u32);
    fmp4.append("AA1");
    end_box(fmp4, mdat1);

    // Fragment 2: omits tfdt (dts continues to 2024) and omits tfhd default_size (inherits trex=4)
    let m2_start = fmp4.len;
    let moof2 = begin_box(fmp4, "moof");
    let traf2 = begin_box(fmp4, "traf");
    let tfhd2 = begin_box(fmp4, "tfhd");
    append_fullbox_hdr(fmp4, 0, kometa::MP4_TFHD_DEFAULT_BASE_IS_MOOF);
    push_be_u32(fmp4, 3);
    end_box(fmp4, tfhd2);
    let trun2 = begin_box(fmp4, "trun");
    append_fullbox_hdr(fmp4, 0, kometa::MP4_TRUN_DATA_OFFSET);
    push_be_u32(fmp4, 1);
    let p2 = fmp4.len; push_be_u32(fmp4, 0);
    end_box(fmp4, trun2);
    end_box(fmp4, traf2);
    end_box(fmp4, moof2);
    let mdat2 = begin_box(fmp4, "mdat");
    patch_be_u32(fmp4, p2, (fmp4.len - m2_start) as! u32);
    fmp4.append("BBB2");
    end_box(fmp4, mdat2);

    let fi, fst = kometa::mp4_parse(fmp4);
    assert(fst.ok() && fi.has_moov && fi.has_moof && fi.audio.is_fragmented);
    var fc, f_ok = kometa::mp4_open_samples(fmp4, fi);
    assert(f_ok);
    let a0, sa0 = fc.next(fmp4);
    assert(sa0.ok() && a0.dts == 1000 && a0.duration == 1024 && a0.slice(fmp4) == "AA1");
    let a1, sa1 = fc.next(fmp4);
    assert(sa1.ok() && a1.dts == 2024 && a1.duration == 1024 && a1.slice(fmp4) == "BBB2");
    let _, sa2 = fc.next(fmp4);
    assert(sa2 == kometa::Mp4Status.End);

    // Seek inside fragmented MP4 cursor
    assert(kometa::mp4_seek_time_us(fc, fmp4, fi, 45_000)); // ~2160 ticks -> fragment 2 (dts=2024, dur=1024)
    let ak, sak = fc.next(fmp4);
    assert(sak.ok() && ak.dts == 2024 && ak.slice(fmp4) == "BBB2");
    assert(kometa::mp4_seek_time_us(fc, fmp4, fi, 100_000)); // past end (3048 ticks = 63.5ms)
    let _, sak_end = fc.next(fmp4);
    assert(sak_end == kometa::Mp4Status.End);
}

fn append_flac_streaminfo_34<B>(out: B&, sr: u32, ch: u8, bps: u8) {
    push_be_u16(out, 4096);
    push_be_u16(out, 4096);
    for i in 0..6 { out.push(0); }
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
    push_be_u32(out, 96000);
    for i in 0..16 { out.push(0); }
}

fn append_simple_mp4_with_stsd<B>(
    out:        B&,
    timescale:  u32,
    sample0:    const u8[:],
    sample1:    const u8[:],
    entry_kind: i64,
) {
    // entry_kind: 0=Opus(family 0), 1=Opus(family 1, 6ch), 2=fLaC(dfLa), 3=mp4a(MP3 0x6B), 4=.mp3
    append_ftyp(out, "ftyp", "isom", 0, "isommp41");
    let moov_b = begin_box(out, "moov");
    append_mvhd_v0(out, timescale, 2048);
    let trk_b = begin_box(out, "trak");
    append_tkhd_v0(out, 1, 2048);
    let mdia_b = begin_box(out, "mdia");
    append_mdhd_v0(out, timescale, 2048);
    append_hdlr(out, "soun", "Audio");
    let minf_b = begin_box(out, "minf");
    let stbl_b = begin_box(out, "stbl");

    let stsd_b = begin_box(out, "stsd");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    let entry_tag = if entry_kind == 0 || entry_kind == 1 {
        "Opus"
    } else if entry_kind == 2 {
        "fLaC"
    } else if entry_kind == 3 {
        "mp4a"
    } else {
        ".mp3"
    };
    let ent_b = begin_box(out, entry_tag);
    for i in 0..6 { out.push(0); }
    push_be_u16(out, 1);
    push_be_u16(out, 0);
    push_be_u16(out, 0);
    push_be_u32(out, 0);
    let hdr_ch: u16 = if entry_kind == 1 { 6 } else { 2 };
    let hdr_sr: u32 = if timescale <= 65535 { timescale } else { 48000 };
    push_be_u16(out, hdr_ch);
    push_be_u16(out, 16);
    push_be_u16(out, 0);
    push_be_u16(out, 0);
    push_be_u32(out, hdr_sr << 16);

    if entry_kind == 0 || entry_kind == 1 {
        let dops_b = begin_box(out, "dOps");
        out.push(0); // dOps version = 0
        out.push(if entry_kind == 1 { 6 } else { 2 });
        push_be_u16(out, 312); // pre_skip
        push_be_u32(out, 48000); // input_sample_rate
        push_be_u16(out, 0); // output_gain
        if entry_kind == 0 {
            out.push(0); // mapping family 0
        } else {
            out.push(1); // mapping family 1 (5.1)
            out.push(4); // stream_count
            out.push(2); // coupled_count
            out.push(0);
            out.push(4);
            out.push(1);
            out.push(2);
            out.push(3);
            out.push(5);
        }
        end_box(out, dops_b);
        let btrt_b = begin_box(out, "btrt");
        push_be_u32(out, 1024);
        push_be_u32(out, 160000);
        push_be_u32(out, 128000);
        end_box(out, btrt_b);
    } else if entry_kind == 2 {
        let dfla_b = begin_box(out, "dfLa");
        append_fullbox_hdr(out, 0, 0);
        out.push(0x00); // last=0, type=0 (STREAMINFO)
        out.push(0);
        out.push(0);
        out.push(34);
        append_flac_streaminfo_34(out, timescale, 2, 24);
        out.push(0x81); // last=1, type=1 (PADDING)
        out.push(0);
        out.push(0);
        out.push(2);
        out.push(0);
        out.push(0);
        end_box(out, dfla_b);
    } else if entry_kind == 3 {
        let esds_b = begin_box(out, "esds");
        append_fullbox_hdr(out, 0, 0);
        out.push(0x03);
        out.push(18);
        push_be_u16(out, 1);
        out.push(0);
        out.push(0x04);
        out.push(13);
        out.push(kometa::MP4_OTI_MPEG1_AUDIO);
        out.push(0x15);
        out.push(0);
        out.push(0);
        out.push(0);
        push_be_u32(out, 320000);
        push_be_u32(out, 192000);
        end_box(out, esds_b);
    }
    end_box(out, ent_b);
    end_box(out, stsd_b);

    let stts_b = begin_box(out, "stts");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    push_be_u32(out, 2);
    push_be_u32(out, 1024);
    end_box(out, stts_b);

    let stsc_b = begin_box(out, "stsc");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    push_be_u32(out, 1);
    push_be_u32(out, 2);
    push_be_u32(out, 1);
    end_box(out, stsc_b);

    let stsz_b = begin_box(out, "stsz");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 2);
    push_be_u32(out, sample0.len as! u32);
    push_be_u32(out, sample1.len as! u32);
    end_box(out, stsz_b);

    let stco_b = begin_box(out, "stco");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    let co_patch = out.len;
    push_be_u32(out, 0);
    end_box(out, stco_b);

    end_box(out, stbl_b);
    end_box(out, minf_b);
    end_box(out, mdia_b);
    end_box(out, trk_b);
    end_box(out, moov_b);

    let mdat_b = begin_box(out, "mdat");
    patch_be_u32(out, co_patch, out.len as! u32);
    out.append(sample0);
    out.append(sample1);
    end_box(out, mdat_b);
}

fn test_opus_flac_mp3_codecs() {
    // 1. Opus (dOps family 0 + btrt)
    var opus_mp4: u8[..1024] = [];
    append_simple_mp4_with_stsd(opus_mp4, 48000, "OPUS_A", "OPUS_B", 0);
    let oi, ost = kometa::mp4_parse(opus_mp4);
    assert(ost.ok() && oi.audio.found);
    assert(oi.audio.codec == kometa::Mp4AudioCodec.Opus);
    assert(!oi.audio.is_aac());
    assert(oi.audio.dops.valid && oi.audio.dops.channels == 2 && oi.audio.dops.pre_skip == 312);
    assert(oi.audio.dops.input_sample_rate == 48000);
    assert(oi.audio.avg_bitrate == 128000 && oi.audio.max_bitrate == 160000);
    let ohead = oi.audio.opus_head_bytes();
    assert(ohead.len == 19 && ohead[0..8] == "OpusHead" && ohead[8] == 1 && ohead[9] == 2);
    assert(ohead[10] == 0x38 && ohead[11] == 0x01); // LE16(312)
    assert(ohead[12] == 0x80 && ohead[13] == 0xBB && ohead[14] == 0 && ohead[15] == 0); // LE32(48000)
    assert(oi.audio.dops.bytes() == ohead);
    var ocur, ok_oc = kometa::mp4_open_samples(opus_mp4, oi);
    assert(ok_oc);
    let os0, oss0 = ocur.next(opus_mp4);
    assert(oss0.ok() && os0.slice(opus_mp4) == "OPUS_A");

    // 2. Opus 5.1 (mapping family 1)
    var opus6_mp4: u8[..1024] = [];
    append_simple_mp4_with_stsd(opus6_mp4, 48000, "O6_0", "O6_1", 1);
    let o6i, o6st = kometa::mp4_parse(opus6_mp4);
    assert(o6st.ok() && o6i.audio.codec == kometa::Mp4AudioCodec.Opus);
    assert(o6i.audio.channels == 6 && o6i.audio.dops.mapping_family == 1);
    assert(o6i.audio.dops.stream_count == 4 && o6i.audio.dops.coupled_count == 2);
    assert(o6i.audio.opus_head_bytes().len == 27);

    // 3. FLAC (fLaC + dfLa with 96 kHz 24-bit STREAMINFO + trailing PADDING block)
    var flac_mp4: u8[..1024] = [];
    append_simple_mp4_with_stsd(flac_mp4, 96000, "FLAC_0", "FLAC_1", 2);
    let fi, fst = kometa::mp4_parse(flac_mp4);
    assert(fst.ok() && fi.audio.codec == kometa::Mp4AudioCodec.Flac && !fi.audio.is_aac());
    assert(fi.audio.flac.valid && fi.audio.sample_rate == 96000);
    assert(fi.audio.channels == 2 && fi.audio.flac.bits_per_sample == 24);
    assert(fi.audio.flac_streaminfo(flac_mp4).len == 34);
    var fcur, ok_fc = kometa::mp4_open_samples(flac_mp4, fi);
    assert(ok_fc);
    let fs0, fss0 = fcur.next(flac_mp4);
    assert(fss0.ok() && fs0.slice(flac_mp4) == "FLAC_0");

    // 4. MP3 via mp4a (OTI 0x6B) and via .mp3 sample entry
    var mp3_a: u8[..1024] = [];
    append_simple_mp4_with_stsd(mp3_a, 44100, "MP3_0", "MP3_1", 3);
    let ma, mast = kometa::mp4_parse(mp3_a);
    assert(mast.ok() && ma.audio.codec == kometa::Mp4AudioCodec.Mp3 && !ma.audio.is_aac());
    assert(ma.audio.object_type_indication == kometa::MP4_OTI_MPEG1_AUDIO);
    assert(ma.audio.avg_bitrate == 192000 && ma.audio.sample_rate == 44100);

    var mp3_b: u8[..1024] = [];
    append_simple_mp4_with_stsd(mp3_b, 44100, "DOT3_0", "DOT3_1", 4);
    let mb, mbst = kometa::mp4_parse(mp3_b);
    assert(mbst.ok() && mb.audio.codec == kometa::Mp4AudioCodec.Mp3 && !mb.audio.is_aac());
    var mcur, ok_mc = kometa::mp4_open_samples(mp3_b, mb);
    assert(ok_mc);
    let ms0, mss0 = mcur.next(mp3_b);
    assert(mss0.ok() && ms0.slice(mp3_b) == "DOT3_0");

    // 5. Reject oversized dOps mapping (ch >= 44 exceeds MP4_MAX_OPUS_HEAD_BYTES=64)
    var bad_dops_stsd: u8[..256] = [];
    let bd_stsd = begin_box(bad_dops_stsd, "stsd");
    append_fullbox_hdr(bad_dops_stsd, 0, 0);
    push_be_u32(bad_dops_stsd, 1);
    let bd_ent = begin_box(bad_dops_stsd, "Opus");
    for i in 0..6 { bad_dops_stsd.push(0); }
    push_be_u16(bad_dops_stsd, 1);
    push_be_u16(bad_dops_stsd, 0);
    push_be_u16(bad_dops_stsd, 0);
    push_be_u32(bad_dops_stsd, 0);
    push_be_u16(bad_dops_stsd, 44);
    push_be_u16(bad_dops_stsd, 16);
    push_be_u16(bad_dops_stsd, 0);
    push_be_u16(bad_dops_stsd, 0);
    push_be_u32(bad_dops_stsd, 48000 << 16);
    let bd_dops = begin_box(bad_dops_stsd, "dOps");
    bad_dops_stsd.push(0);
    bad_dops_stsd.push(44); // 21 + 44 = 65 > 64
    push_be_u16(bad_dops_stsd, 0);
    push_be_u32(bad_dops_stsd, 48000);
    push_be_u16(bad_dops_stsd, 0);
    bad_dops_stsd.push(1);
    bad_dops_stsd.push(4);
    bad_dops_stsd.push(2);
    for i in 0..44 { bad_dops_stsd.push(i as! u8); }
    end_box(bad_dops_stsd, bd_dops);
    end_box(bad_dops_stsd, bd_ent);
    end_box(bad_dops_stsd, bd_stsd);
    let bd_box, bd_st = kometa::mp4_next_box(bad_dops_stsd, 0, bad_dops_stsd.len, true);
    assert(bd_st.ok());
    var bd_trk = kometa::Mp4AudioTrack { found: true, .. };
    assert(!kometa::mp4_parse_stsd(bad_dops_stsd, bd_box, bd_trk));
}

fn test_mp4_seek_time_us_and_moov_probe() {
    // 1. Seek across stts runs + multi-chunk stsc + variable stsz + stco gaps
    var m4a: u8[..1024] = [];
    append_ftyp(m4a, "ftyp", "M4A ", 0, "isomM4A ");
    let moov_start = m4a.len;
    let moov_b = begin_box(m4a, "moov");
    append_mvhd_v0(m4a, 44100, 4608);
    let trk_b = begin_box(m4a, "trak");
    append_tkhd_v0(m4a, 1, 4608);
    let mdia_b = begin_box(m4a, "mdia");
    append_mdhd_v0(m4a, 44100, 4608);
    append_hdlr(m4a, "soun", "Audio");
    let minf_b = begin_box(m4a, "minf");
    let stbl_b = begin_box(m4a, "stbl");
    let asc: u8[2] = [0x12, 0x10];
    append_stsd_mp4a(m4a, 2, 44100, asc);

    // stts: (3 samples @ 1024), (2 samples @ 768) => 0, 1024, 2048, 3072, 3840 (end=4608)
    let stts_b = begin_box(m4a, "stts");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 2);
    push_be_u32(m4a, 3);
    push_be_u32(m4a, 1024);
    push_be_u32(m4a, 2);
    push_be_u32(m4a, 768);
    end_box(m4a, stts_b);

    // stsc: chunk 1 -> 2 samples, chunk 2 -> 1 sample, chunk 3 -> 2 samples
    let stsc_b = begin_box(m4a, "stsc");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 3);
    push_be_u32(m4a, 1); push_be_u32(m4a, 2); push_be_u32(m4a, 1);
    push_be_u32(m4a, 2); push_be_u32(m4a, 1); push_be_u32(m4a, 1);
    push_be_u32(m4a, 3); push_be_u32(m4a, 2); push_be_u32(m4a, 1);
    end_box(m4a, stsc_b);

    // stsz: [4, 5, 3, 6, 4]
    let stsz_b = begin_box(m4a, "stsz");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 0);
    push_be_u32(m4a, 5);
    push_be_u32(m4a, 4);
    push_be_u32(m4a, 5);
    push_be_u32(m4a, 3);
    push_be_u32(m4a, 6);
    push_be_u32(m4a, 4);
    end_box(m4a, stsz_b);

    let stco_b = begin_box(m4a, "stco");
    append_fullbox_hdr(m4a, 0, 0);
    push_be_u32(m4a, 3);
    let c0_p = m4a.len; push_be_u32(m4a, 0);
    let c1_p = m4a.len; push_be_u32(m4a, 0);
    let c2_p = m4a.len; push_be_u32(m4a, 0);
    end_box(m4a, stco_b);

    end_box(m4a, stbl_b);
    end_box(m4a, minf_b);
    end_box(m4a, mdia_b);
    end_box(m4a, trk_b);
    end_box(m4a, moov_b);
    let moov_size = m4a.len - moov_start;

    let mdat_b = begin_box(m4a, "mdat");
    patch_be_u32(m4a, c0_p, m4a.len as! u32);
    m4a.append("SMP0SMP_1");
    m4a.push(0xAA);
    patch_be_u32(m4a, c1_p, m4a.len as! u32);
    m4a.append("S_2");
    m4a.push(0xBB);
    patch_be_u32(m4a, c2_p, m4a.len as! u32);
    m4a.append("SAMP_3SMP4");
    end_box(m4a, mdat_b);

    let info, st = kometa::mp4_parse(m4a);
    assert(st.ok());
    var cur, ok = kometa::mp4_open_samples(m4a, info);
    assert(ok);

    // Seek inside sample 1 (dts=1024..2048 -> ~23220..46439 us)
    assert(kometa::mp4_seek_time_us(cur, m4a, info, 30_000));
    let s1, ss1 = cur.next(m4a);
    assert(ss1.ok() && s1.sample_idx == 1 && s1.dts == 1024 && s1.slice(m4a) == "SMP_1");

    // Seek inside sample 4 (dts=3840..4608 -> ~87075..104489 us, second sample in chunk 3)
    assert(kometa::mp4_seek_time_us(cur, m4a, info, 90_000));
    let s4, ss4 = cur.next(m4a);
    assert(ss4.ok() && s4.sample_idx == 4 && s4.dts == 3840 && s4.duration == 768 && s4.slice(m4a) == "SMP4");
    let _, ss5 = cur.next(m4a);
    assert(ss5 == kometa::Mp4Status.End);

    // Seek past end -> End, then seek back to 0 -> sample 0
    assert(kometa::mp4_seek_time_us(cur, m4a, info, 500_000));
    let _, sse = cur.next(m4a);
    assert(sse == kometa::Mp4Status.End);

    assert(kometa::mp4_seek_time_us(cur, m4a, info, 0));
    let s0, ss0 = cur.next(m4a);
    assert(ss0.ok() && s0.sample_idx == 0 && s0.slice(m4a) == "SMP0");

    // 2. mp4_probe_moov_location: faststart vs non-faststart Range streaming hints
    let p_fast = kometa::mp4_probe_moov_location(m4a);
    assert(p_fast.location == kometa::Mp4MoovLocation.Found && !p_fast.mdat_precedes_moov);
    assert(p_fast.moov_offset == moov_start && p_fast.moov_size == moov_size);

    // Non-faststart layout: ftyp + mdat (before moov) + moov
    var nf: u8[..512] = [];
    append_ftyp(nf, "ftyp", "isom", 0, "isom");
    let nf_mdat_off = nf.len;
    let nf_mdat = begin_box(nf, "mdat");
    nf.append("AUDIO_PAYLOAD_BYTES_12345");
    end_box(nf, nf_mdat);
    let nf_moov_off = nf.len;
    let nf_moov = begin_box(nf, "moov");
    append_mvhd_v0(nf, 48000, 1024);
    end_box(nf, nf_moov);
    let nf_moov_sz = nf.len - nf_moov_off;

    // Truncated inside mdat -> AfterMdat with exact moov byte offset hint!
    let p_after = kometa::mp4_probe_moov_location(nf[0..nf_mdat_off + 12]);
    assert(p_after.location == kometa::Mp4MoovLocation.AfterMdat);
    assert(p_after.mdat_precedes_moov && p_after.mdat_offset == nf_mdat_off);
    assert(p_after.hint_offset == nf_moov_off);

    // Truncated inside moov -> MoovTruncated with exact moov offset & size!
    let p_trunc = kometa::mp4_probe_moov_location(nf[0..nf_moov_off + 16]);
    assert(p_trunc.location == kometa::Mp4MoovLocation.MoovTruncated);
    assert(p_trunc.mdat_precedes_moov && p_trunc.moov_offset == nf_moov_off && p_trunc.moov_size == nf_moov_sz);
    assert(p_trunc.hint_offset == nf_moov_off && p_trunc.hint_size == nf_moov_sz);

    // Complete non-faststart -> Found with mdat_precedes_moov == true
    let p_done = kometa::mp4_probe_moov_location(nf);
    assert(p_done.location == kometa::Mp4MoovLocation.Found && p_done.mdat_precedes_moov);
    assert(p_done.moov_offset == nf_moov_off && p_done.moov_size == nf_moov_sz);

    // Truncated ftyp only -> NeedMore
    let p_ftyp = kometa::mp4_probe_moov_location(nf[0..nf_mdat_off]);
    assert(p_ftyp.location == kometa::Mp4MoovLocation.NeedMore && p_ftyp.hint_offset == nf_mdat_off);
}

fn append_alac_cookie_24<B>(
    out:         B&,
    frame_len:   u32,
    bit_depth:   u8,
    channels:    u8,
    max_frame:   u32,
    avg_bitrate: u32,
    sample_rate: u32,
) {
    push_be_u32(out, frame_len);
    out.push(0); // compatible_version
    out.push(bit_depth);
    out.push(40); // pb
    out.push(10); // mb
    out.push(14); // kb
    out.push(channels);
    push_be_u16(out, 255); // max_run
    push_be_u32(out, max_frame);
    push_be_u32(out, avg_bitrate);
    push_be_u32(out, sample_rate);
}

fn append_audio_entry_header<B>(out: B&, tag: const u8[:], version: u16, channels: u16, sample_bits: u16, sr_hz: u32) -> i64 {
    let b = begin_box(out, tag);
    for i in 0..6 { out.push(0); }
    push_be_u16(out, 1);
    push_be_u16(out, version);
    push_be_u16(out, 0);
    push_be_u32(out, 0);
    push_be_u16(out, channels);
    push_be_u16(out, sample_bits);
    push_be_u16(out, 0);
    push_be_u16(out, 0);
    push_be_u32(out, sr_hz << 16);
    if version == 1 {
        for i in 0..16 { out.push(0); }
    }
    return b;
}

fn append_stbl_two_samples<B>(out: B&, sample0: const u8[:], sample1: const u8[:]) -> i64 {
    let stts_b = begin_box(out, "stts");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    push_be_u32(out, 2);
    push_be_u32(out, 4096);
    end_box(out, stts_b);

    let stsc_b = begin_box(out, "stsc");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    push_be_u32(out, 1);
    push_be_u32(out, 2);
    push_be_u32(out, 1);
    end_box(out, stsc_b);

    let stsz_b = begin_box(out, "stsz");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 2);
    push_be_u32(out, sample0.len as! u32);
    push_be_u32(out, sample1.len as! u32);
    end_box(out, stsz_b);

    let stco_b = begin_box(out, "stco");
    append_fullbox_hdr(out, 0, 0);
    push_be_u32(out, 1);
    let co_patch = out.len;
    push_be_u32(out, 0);
    end_box(out, stco_b);
    return co_patch;
}

fn test_alac_and_wave_alac() {
    // 1. Standard ISO BMFF `alac` sample entry with FullBox header + 24-byte cookie (96 kHz, 24-bit, 2 ch)
    var buf: u8[..1024] = [];
    append_ftyp(buf, "ftyp", "M4A ", 0, "isomM4A ");
    let moov_b = begin_box(buf, "moov");
    append_mvhd_v0(buf, 96000, 8192);
    let trk_b = begin_box(buf, "trak");
    append_tkhd_v0(buf, 1, 8192);
    let mdia_b = begin_box(buf, "mdia");
    append_mdhd_v0(buf, 96000, 8192);
    append_hdlr(buf, "soun", "Apple Lossless");
    let minf_b = begin_box(buf, "minf");
    let stbl_b = begin_box(buf, "stbl");

    let stsd_b = begin_box(buf, "stsd");
    append_fullbox_hdr(buf, 0, 0);
    push_be_u32(buf, 1);
    let ent_b = append_audio_entry_header(buf, "alac", 0, 2, 24, 48000);
    let alac_b = begin_box(buf, "alac");
    append_fullbox_hdr(buf, 0, 0);
    let cookie_start = buf.len;
    append_alac_cookie_24(buf, 4096, 24, 2, 12288, 1411200, 96000);
    let cookie_end = buf.len;
    end_box(buf, alac_b);
    end_box(buf, ent_b);
    end_box(buf, stsd_b);

    let co_patch = append_stbl_two_samples(buf, "ALAC_PKT0", "ALAC_PKT1");
    end_box(buf, stbl_b);
    end_box(buf, minf_b);
    end_box(buf, mdia_b);
    end_box(buf, trk_b);
    end_box(buf, moov_b);

    let mdat_b = begin_box(buf, "mdat");
    patch_be_u32(buf, co_patch, buf.len as! u32);
    buf.append("ALAC_PKT0");
    buf.append("ALAC_PKT1");
    end_box(buf, mdat_b);

    let info, st = kometa::mp4_parse(buf);
    assert(st.ok() && info.reject_reason == kometa::Mp4RejectReason.None);
    assert(info.audio.found && info.audio.codec == kometa::Mp4AudioCodec.Alac);
    assert(info.audio.is_alac() && !info.audio.is_aac());
    assert(info.audio.alac.valid && info.audio.alac.frame_length == 4096);
    assert(info.audio.alac.bit_depth == 24 && info.audio.alac.pb == 40 && info.audio.alac.mb == 10 && info.audio.alac.kb == 14);
    assert(info.audio.alac.channels == 2 && info.audio.alac.max_run == 255 && info.audio.alac.max_frame_bytes == 12288);
    assert(info.audio.alac.avg_bitrate == 1411200 && info.audio.alac.sample_rate == 96000);
    assert(info.audio.channels == 2 && info.audio.sample_rate == 96000 && info.audio.avg_bitrate == 1411200);
    assert(info.audio.alac_magic_cookie() == buf[cookie_start..cookie_end]);
    assert(info.audio.alac.bytes() == buf[cookie_start..cookie_end]);

    var cur, ok_c = kometa::mp4_open_samples(buf, info);
    assert(ok_c);
    let s0, st0 = cur.next(buf);
    assert(st0.ok() && s0.slice(buf) == "ALAC_PKT0");
    let s1, st1 = cur.next(buf);
    assert(st1.ok() && s1.slice(buf) == "ALAC_PKT1");

    // 2. QuickTime `wave` -> `frma("alac")` -> raw 24-byte `alac` cookie (no FullBox header) + 8-byte zero terminator
    var qt: u8[..1024] = [];
    append_ftyp(qt, "ftyp", "qt  ", 0, "qt  ");
    let qmoov = begin_box(qt, "moov");
    append_mvhd_v0(qt, 44100, 8192);
    let qtrk = begin_box(qt, "trak");
    append_tkhd_v0(qt, 1, 8192);
    let qmdia = begin_box(qt, "mdia");
    append_mdhd_v0(qt, 44100, 8192);
    append_hdlr(qt, "soun", "QT ALAC");
    let qminf = begin_box(qt, "minf");
    let qstbl = begin_box(qt, "stbl");

    let qstsd = begin_box(qt, "stsd");
    append_fullbox_hdr(qt, 0, 0);
    push_be_u32(qt, 1);
    let qent = append_audio_entry_header(qt, "alac", 1, 2, 16, 44100);
    let wave_b = begin_box(qt, "wave");
    let frma_b = begin_box(qt, "frma");
    qt.append("alac");
    end_box(qt, frma_b);
    let raw_alac_b = begin_box(qt, "alac");
    append_alac_cookie_24(qt, 4096, 16, 2, 8192, 705600, 44100);
    end_box(qt, raw_alac_b);
    push_be_u32(qt, 8);
    push_be_u32(qt, 0);
    end_box(qt, wave_b);
    end_box(qt, qent);
    end_box(qt, qstsd);

    let qco_patch = append_stbl_two_samples(qt, "QT_A0", "QT_A1");
    end_box(qt, qstbl);
    end_box(qt, qminf);
    end_box(qt, qmdia);
    end_box(qt, qtrk);
    end_box(qt, qmoov);

    let qmdat = begin_box(qt, "mdat");
    patch_be_u32(qt, qco_patch, qt.len as! u32);
    qt.append("QT_A0");
    qt.append("QT_A1");
    end_box(qt, qmdat);

    let qinfo, qst = kometa::mp4_parse(qt);
    assert(qst.ok() && qinfo.audio.is_alac());
    assert(qinfo.audio.alac.bit_depth == 16 && qinfo.audio.sample_rate == 44100 && qinfo.audio.channels == 2);
    assert(qinfo.audio.alac_magic_cookie().len == 24);
    var qcur, qok = kometa::mp4_open_samples(qt, qinfo);
    assert(qok);
    let qs0, qst0 = qcur.next(qt);
    assert(qst0.ok() && qs0.slice(qt) == "QT_A0");

    // 3. Invalid ALAC bit depth (12) rejected cleanly
    var bad_alac: u8[..128] = [];
    let bstsd = begin_box(bad_alac, "stsd");
    append_fullbox_hdr(bad_alac, 0, 0);
    push_be_u32(bad_alac, 1);
    let bent = append_audio_entry_header(bad_alac, "alac", 0, 2, 16, 44100);
    let balac = begin_box(bad_alac, "alac");
    append_fullbox_hdr(bad_alac, 0, 0);
    append_alac_cookie_24(bad_alac, 4096, 12, 2, 4096, 512000, 44100);
    end_box(bad_alac, balac);
    end_box(bad_alac, bent);
    end_box(bad_alac, bstsd);
    let bbox, bst = kometa::mp4_next_box(bad_alac, 0, bad_alac.len, true);
    assert(bst.ok());
    var btrk = kometa::Mp4AudioTrack { found: true, .. };
    assert(!kometa::mp4_parse_stsd(bad_alac, bbox, btrk));
}

fn test_ac3_and_eac3() {
    // 1. AC-3 (`ac-3` + `dac3`): fscod=0 (48000), bsid=8, bsmod=0, acmod=7 (5ch), lfe=1 -> 6ch, 384 kbps
    var ac3: u8[..1024] = [];
    append_ftyp(ac3, "ftyp", "mp42", 0, "isommp42");
    let moov_b = begin_box(ac3, "moov");
    append_mvhd_v0(ac3, 48000, 3072);
    let trk_b = begin_box(ac3, "trak");
    append_tkhd_v0(ac3, 1, 3072);
    let mdia_b = begin_box(ac3, "mdia");
    append_mdhd_v0(ac3, 48000, 3072);
    append_hdlr(ac3, "soun", "Dolby AC3");
    let minf_b = begin_box(ac3, "minf");
    let stbl_b = begin_box(ac3, "stbl");

    let stsd_b = begin_box(ac3, "stsd");
    append_fullbox_hdr(ac3, 0, 0);
    push_be_u32(ac3, 1);
    let ent_b = append_audio_entry_header(ac3, "ac-3", 0, 2, 16, 48000);
    let dac3_b = begin_box(ac3, "dac3");
    // 0x103DC0: fscod=0, bsid=8, bsmod=0, acmod=7, lfe=1, br_code=14 (384 kbps)
    ac3.push(0x10);
    ac3.push(0x3D);
    ac3.push(0xC0);
    end_box(ac3, dac3_b);
    end_box(ac3, ent_b);
    end_box(ac3, stsd_b);

    let co_patch = append_stbl_two_samples(ac3, "AC3_F0", "AC3_F1");
    end_box(ac3, stbl_b);
    end_box(ac3, minf_b);
    end_box(ac3, mdia_b);
    end_box(ac3, trk_b);
    end_box(ac3, moov_b);

    let mdat_b = begin_box(ac3, "mdat");
    patch_be_u32(ac3, co_patch, ac3.len as! u32);
    ac3.append("AC3_F0");
    ac3.append("AC3_F1");
    end_box(ac3, mdat_b);

    let ainfo, ast = kometa::mp4_parse(ac3);
    assert(ast.ok() && ainfo.reject_reason == kometa::Mp4RejectReason.None);
    assert(ainfo.audio.codec == kometa::Mp4AudioCodec.Ac3 && ainfo.audio.is_ac3() && !ainfo.audio.is_eac3());
    assert(!ainfo.audio.ac3.is_eac3 && ainfo.audio.ac3.valid);
    assert(ainfo.audio.sample_rate == 48000 && ainfo.audio.channels == 6);
    assert(ainfo.audio.ac3.bsid == 8 && ainfo.audio.ac3.acmod == 7 && ainfo.audio.ac3.lfe_on);
    assert(ainfo.audio.ac3.data_rate_kbps == 384 && ainfo.audio.ac3_config_bytes().len == 3);
    assert(ainfo.audio.ac3.bytes() == "\x10\x3D\xC0");

    // 2. E-AC-3 (`ec-3` + `dec3`): 48000 Hz, 768 kbps, num_ind_sub=1, 5.1 + Lrs/Rrs dependent substream -> 7.1 (8 ch)
    var eac3: u8[..1024] = [];
    append_ftyp(eac3, "ftyp", "mp42", 0, "isommp42");
    let emoov = begin_box(eac3, "moov");
    append_mvhd_v0(eac3, 48000, 3072);
    let etrk = begin_box(eac3, "trak");
    append_tkhd_v0(eac3, 1, 3072);
    let emdia = begin_box(eac3, "mdia");
    append_mdhd_v0(eac3, 48000, 3072);
    append_hdlr(eac3, "soun", "Dolby EAC3");
    let eminf = begin_box(eac3, "minf");
    let estbl = begin_box(eac3, "stbl");

    let estsd = begin_box(eac3, "stsd");
    append_fullbox_hdr(eac3, 0, 0);
    push_be_u32(eac3, 1);
    let eent = append_audio_entry_header(eac3, "ec-3", 0, 2, 16, 48000);
    let dec3_b = begin_box(eac3, "dec3");
    push_be_u16(eac3, 768 << 3); // data_rate=768, num_ind_sub=1
    // w = 0x200F02 (fscod=0, bsid=16, bsmod=0, acmod=7, lfe=1, num_dep_sub=1, chan_loc_hi=0) + chan_loc_lo=0x80 (Lrs/Rrs)
    eac3.push(0x20);
    eac3.push(0x0F);
    eac3.push(0x02);
    eac3.push(0x80);
    end_box(eac3, dec3_b);
    end_box(eac3, eent);
    end_box(eac3, estsd);

    let eco_patch = append_stbl_two_samples(eac3, "EC3_0", "EC3_1");
    end_box(eac3, estbl);
    end_box(eac3, eminf);
    end_box(eac3, emdia);
    end_box(eac3, etrk);
    end_box(eac3, emoov);

    let emdat = begin_box(eac3, "mdat");
    patch_be_u32(eac3, eco_patch, eac3.len as! u32);
    eac3.append("EC3_0");
    eac3.append("EC3_1");
    end_box(eac3, emdat);

    let einfo, est = kometa::mp4_parse(eac3);
    assert(est.ok() && einfo.reject_reason == kometa::Mp4RejectReason.None);
    assert(einfo.audio.codec == kometa::Mp4AudioCodec.Eac3 && einfo.audio.is_eac3() && !einfo.audio.is_ac3());
    assert(einfo.audio.ac3.is_eac3 && einfo.audio.ac3.valid);
    assert(einfo.audio.sample_rate == 48000 && einfo.audio.channels == 8);
    assert(einfo.audio.ac3.bsid == 16 && einfo.audio.ac3.data_rate_kbps == 768 && einfo.audio.ac3.num_ind_sub == 1);
    assert(einfo.audio.ac3_config_bytes().len == 6);
    var ecur, eok = kometa::mp4_open_samples(eac3, einfo);
    assert(eok);
    let es0, est0 = ecur.next(eac3);
    assert(est0.ok() && es0.slice(eac3) == "EC3_0");
}

fn parse_single_pcm_stsd(
    tag:         const u8[:],
    version:     u16,
    ch:          u16,
    hdr_bits:    u16,
    sr_hz:       u32,
    v2_f64_bits: u64,
    v2_bits:     u32,
    v2_flags:    u32,
    add_pcmc:    bool,
    pcmc_flags:  u8,
    pcmc_bits:   u8,
    add_enda:    bool,
    enda_little: u16,
) -> kometa::Mp4AudioTrack {
    var stsd: u8[..160] = [];
    let sb = begin_box(stsd, "stsd");
    append_fullbox_hdr(stsd, 0, 0);
    push_be_u32(stsd, 1);
    if version == 2 {
        let eb = begin_box(stsd, tag);
        for i in 0..6 { stsd.push(0); }
        push_be_u16(stsd, 1);
        push_be_u16(stsd, 2);
        push_be_u16(stsd, 0);
        push_be_u32(stsd, 0);
        for i in 0..16 { stsd.push(0); }
        push_be_u64(stsd, v2_f64_bits);
        push_be_u32(stsd, ch);
        push_be_u32(stsd, 0x7F000000);
        push_be_u32(stsd, v2_bits);
        push_be_u32(stsd, v2_flags);
        push_be_u32(stsd, 0);
        push_be_u32(stsd, 0);
        end_box(stsd, eb);
    } else {
        let eb = append_audio_entry_header(stsd, tag, version, ch, hdr_bits, sr_hz);
        if add_pcmc {
            let pb = begin_box(stsd, "pcmC");
            append_fullbox_hdr(stsd, 0, 0);
            stsd.push(pcmc_flags);
            stsd.push(pcmc_bits);
            end_box(stsd, pb);
        }
        if add_enda {
            let nb = begin_box(stsd, "enda");
            push_be_u16(stsd, enda_little);
            end_box(stsd, nb);
        }
        end_box(stsd, eb);
    }
    let box, st = kometa::mp4_next_box(stsd, 0, stsd.len, true);
    assert(st.ok());
    var trk = kometa::Mp4AudioTrack { found: true, .. };
    assert(kometa::mp4_parse_stsd(stsd, box, trk));
    return trk;
}

fn test_pcm_variants() {
    // 1. `lpcm` v2 (96000 Hz f64 BE = 0x40F7_7000_0000_0000, 2 ch, 24-bit signed BE)
    let t_lpcm = parse_single_pcm_stsd(
        "lpcm",
        2,
        2,
        16,
        96000,
        0x40F7_7000_0000_0000,
        24,
        kometa::MP4_LPCM_FLAG_SIGNED | kometa::MP4_LPCM_FLAG_BIG_END,
        false,
        0,
        0,
        false,
        0,
    );
    assert(t_lpcm.is_pcm() && t_lpcm.pcm.encoding == kometa::Mp4PcmEncoding.Lpcm);
    assert(t_lpcm.pcm.bits_per_sample == 24 && t_lpcm.channels == 2 && t_lpcm.sample_rate == 96000);
    assert(t_lpcm.pcm.is_big_endian && t_lpcm.pcm.is_signed && !t_lpcm.pcm.is_float);

    // 2. `ipcm` v0 + `pcmC` (fmt_flags=1 LE, 24-bit)
    let t_ipcm = parse_single_pcm_stsd("ipcm", 0, 2, 16, 48000, 0, 0, 0, true, 1, 24, false, 0);
    assert(t_ipcm.is_pcm() && t_ipcm.pcm.encoding == kometa::Mp4PcmEncoding.Ipcm);
    assert(t_ipcm.pcm.bits_per_sample == 24 && !t_ipcm.pcm.is_big_endian && t_ipcm.pcm.is_signed && !t_ipcm.pcm.is_float);

    // 3. `sowt` LE 16-bit, `twos` + `enda(little=1)` override, `fl32` BE, `fl64` BE, `raw `, `in24`, `in32`, `ulaw`, `alaw`
    let t_sowt = parse_single_pcm_stsd("sowt", 0, 2, 16, 44100, 0, 0, 0, false, 0, 0, false, 0);
    assert(t_sowt.is_pcm() && t_sowt.pcm.encoding == kometa::Mp4PcmEncoding.Sowt && !t_sowt.pcm.is_big_endian && t_sowt.pcm.is_signed);

    let t_twos = parse_single_pcm_stsd("twos", 0, 2, 16, 44100, 0, 0, 0, false, 0, 0, true, 1);
    assert(t_twos.is_pcm() && t_twos.pcm.encoding == kometa::Mp4PcmEncoding.Twos && !t_twos.pcm.is_big_endian);

    let t_fl32 = parse_single_pcm_stsd("fl32", 0, 2, 32, 48000, 0, 0, 0, false, 0, 0, false, 0);
    assert(t_fl32.is_pcm() && t_fl32.pcm.encoding == kometa::Mp4PcmEncoding.Fl32 && t_fl32.pcm.bits_per_sample == 32 && t_fl32.pcm.is_float && t_fl32.pcm.is_big_endian);

    let t_fl64 = parse_single_pcm_stsd("fl64", 0, 2, 64, 48000, 0, 0, 0, false, 0, 0, false, 0);
    assert(t_fl64.is_pcm() && t_fl64.pcm.encoding == kometa::Mp4PcmEncoding.Fl64 && t_fl64.pcm.bits_per_sample == 64 && t_fl64.pcm.is_float);

    let t_raw = parse_single_pcm_stsd("raw ", 0, 1, 8, 22050, 0, 0, 0, false, 0, 0, false, 0);
    assert(t_raw.is_pcm() && t_raw.pcm.encoding == kometa::Mp4PcmEncoding.RawU8 && t_raw.pcm.bits_per_sample == 8 && !t_raw.pcm.is_signed);

    let t_in24 = parse_single_pcm_stsd("in24", 0, 2, 24, 48000, 0, 0, 0, false, 0, 0, false, 0);
    assert(t_in24.is_pcm() && t_in24.pcm.encoding == kometa::Mp4PcmEncoding.In24 && t_in24.pcm.bits_per_sample == 24 && t_in24.pcm.is_big_endian);

    let t_in32 = parse_single_pcm_stsd("in32", 0, 2, 32, 48000, 0, 0, 0, false, 0, 0, false, 0);
    assert(t_in32.is_pcm() && t_in32.pcm.encoding == kometa::Mp4PcmEncoding.In32 && t_in32.pcm.bits_per_sample == 32);

    let t_ulaw = parse_single_pcm_stsd("ulaw", 0, 1, 8, 8000, 0, 0, 0, false, 0, 0, false, 0);
    assert(t_ulaw.is_pcm() && t_ulaw.pcm.encoding == kometa::Mp4PcmEncoding.Ulaw && t_ulaw.pcm.bits_per_sample == 8);

    let t_alaw = parse_single_pcm_stsd("alaw", 0, 1, 8, 8000, 0, 0, 0, false, 0, 0, false, 0);
    assert(t_alaw.is_pcm() && t_alaw.pcm.encoding == kometa::Mp4PcmEncoding.Alaw && t_alaw.pcm.bits_per_sample == 8);
}

fn test_reject_reasons() {
    // 1. DrmProtected (`enca` + `sinf`) and `mp4_open_samples` denial
    var drm: u8[..1024] = [];
    append_ftyp(drm, "ftyp", "M4P ", 0, "isomM4P ");
    let dmoov = begin_box(drm, "moov");
    append_mvhd_v0(drm, 44100, 1024);
    let dtrk = begin_box(drm, "trak");
    append_tkhd_v0(drm, 1, 1024);
    let dmdia = begin_box(drm, "mdia");
    append_mdhd_v0(drm, 44100, 1024);
    append_hdlr(drm, "soun", "DRM Audio");
    let dminf = begin_box(drm, "minf");
    let dstbl = begin_box(drm, "stbl");
    let dstsd = begin_box(drm, "stsd");
    append_fullbox_hdr(drm, 0, 0);
    push_be_u32(drm, 1);
    let enca = append_audio_entry_header(drm, "enca", 0, 2, 16, 44100);
    let sinf = begin_box(drm, "sinf");
    let frma = begin_box(drm, "frma");
    drm.append("mp4a");
    end_box(drm, frma);
    let schm = begin_box(drm, "schm");
    append_fullbox_hdr(drm, 0, 0);
    drm.append("cenc");
    push_be_u32(drm, 0x00010000);
    end_box(drm, schm);
    end_box(drm, sinf);
    end_box(drm, enca);
    end_box(drm, dstsd);
    let dco = append_stbl_two_samples(drm, "ENC0", "ENC1");
    end_box(drm, dstbl);
    end_box(drm, dminf);
    end_box(drm, dmdia);
    end_box(drm, dtrk);
    end_box(drm, dmoov);
    let dmdat = begin_box(drm, "mdat");
    patch_be_u32(drm, dco, drm.len as! u32);
    drm.append("ENC0ENC1");
    end_box(drm, dmdat);

    let dinfo, dst = kometa::mp4_parse(drm);
    assert(dst.ok() && dinfo.audio.found && dinfo.audio.is_encrypted);
    assert(dinfo.reject_reason == kometa::Mp4RejectReason.DrmProtected);
    assert(!dinfo.audio.is_aac());
    let _, ok_drm_cur = kometa::mp4_open_samples(drm, dinfo);
    assert(!ok_drm_cur);

    // Also `drms` sample entry triggers DrmProtected
    var drms: u8[..1024] = [];
    append_ftyp(drms, "ftyp", "M4P ", 0, "isom");
    let rmoov = begin_box(drms, "moov");
    append_mvhd_v0(drms, 44100, 1024);
    let rtrk = begin_box(drms, "trak");
    append_tkhd_v0(drms, 1, 1024);
    let rmdia = begin_box(drms, "mdia");
    append_mdhd_v0(drms, 44100, 1024);
    append_hdlr(drms, "soun", "iTunes FairPlay");
    let rminf = begin_box(drms, "minf");
    let rstbl = begin_box(drms, "stbl");
    let rstsd = begin_box(drms, "stsd");
    append_fullbox_hdr(drms, 0, 0);
    push_be_u32(drms, 1);
    let rent = append_audio_entry_header(drms, "drms", 0, 2, 16, 44100);
    end_box(drms, rent);
    end_box(drms, rstsd);
    end_box(drms, rstbl);
    end_box(drms, rminf);
    end_box(drms, rmdia);
    end_box(drms, rtrk);
    end_box(drms, rmoov);
    let rinfo, rst = kometa::mp4_parse(drms);
    assert(rst.ok() && rinfo.reject_reason == kometa::Mp4RejectReason.DrmProtected);

    // 2. UnsupportedCodec (video-only MP4 and unknown audio FourCC `xyz1`)
    var vid: u8[..512] = [];
    append_ftyp(vid, "ftyp", "isom", 0, "isom");
    let vmoov = begin_box(vid, "moov");
    append_mvhd_v0(vid, 90000, 90000);
    let vtrk = begin_box(vid, "trak");
    append_tkhd_v0(vid, 1, 90000);
    let vmdia = begin_box(vid, "mdia");
    append_mdhd_v0(vid, 90000, 90000);
    append_hdlr(vid, "vide", "VideoOnly");
    let vminf = begin_box(vid, "minf");
    let vstbl = begin_box(vid, "stbl");
    end_box(vid, vstbl);
    end_box(vid, vminf);
    end_box(vid, vmdia);
    end_box(vid, vtrk);
    end_box(vid, vmoov);
    let vinfo, vst = kometa::mp4_parse(vid);
    assert(vst.ok() && !vinfo.audio.found && vinfo.reject_reason == kometa::Mp4RejectReason.UnsupportedCodec);

    var unk: u8[..512] = [];
    append_ftyp(unk, "ftyp", "isom", 0, "isom");
    let umoov = begin_box(unk, "moov");
    append_mvhd_v0(unk, 48000, 1024);
    let utrk = begin_box(unk, "trak");
    append_tkhd_v0(unk, 1, 1024);
    let umdia = begin_box(unk, "mdia");
    append_mdhd_v0(unk, 48000, 1024);
    append_hdlr(unk, "soun", "Unknown");
    let uminf = begin_box(unk, "minf");
    let ustbl = begin_box(unk, "stbl");
    let ustsd = begin_box(unk, "stsd");
    append_fullbox_hdr(unk, 0, 0);
    push_be_u32(unk, 1);
    let uent = append_audio_entry_header(unk, "xyz1", 0, 2, 16, 48000);
    end_box(unk, uent);
    end_box(unk, ustsd);
    end_box(unk, ustbl);
    end_box(unk, uminf);
    end_box(unk, umdia);
    end_box(unk, utrk);
    end_box(unk, umoov);
    let uinfo, ust = kometa::mp4_parse(unk);
    assert(ust.ok() && uinfo.audio.found && uinfo.reject_reason == kometa::Mp4RejectReason.UnsupportedCodec);

    // 3. InvalidContainer (box size < 8 or unrecognized non-MP4 boxes)
    let bad_info, bad_st = kometa::mp4_parse("\x00\x00\x00\x05free");
    assert(bad_st == kometa::Mp4Status.Invalid && bad_info.reject_reason == kometa::Mp4RejectReason.InvalidContainer);
    let bad_info2, bad_st2 = kometa::mp4_parse("\x00\x00\x00\x08nope");
    assert(bad_st2 == kometa::Mp4Status.Invalid && bad_info2.reject_reason == kometa::Mp4RejectReason.InvalidContainer);

    // 4. MoovTooLarge from one-shot and streaming compactor
    var small_out: u8[..64] = [];
    let rej_small = kometa::mp4_compact_moov(drm, small_out);
    assert(rej_small == kometa::Mp4RejectReason.MoovTooLarge && small_out.len == 0);

    var comp = kometa::mp4_moov_compactor_init(64);
    var scratch_out: u8[..1024] = [];
    let _, cst = comp.feed(drm, scratch_out);
    assert(cst == kometa::Mp4Status.Invalid && comp.reject_reason == kometa::Mp4RejectReason.MoovTooLarge);
}

fn test_moov_compactor_large_udta_covr() {
    // Build >512 KiB `moov` containing:
    //   ftyp + moov(mvhd + vide trak [dropped] + soun trak(edts[dropped] + mp4a + dinf[dropped] + stbl + ctts[dropped]) + udta/meta/ilst/covr(600 KiB)[skipped]) + mdat
    var pre: u8[..2048] = [];
    append_ftyp(pre, "ftyp", "M4A ", 0, "isomM4A ");

    let moov_start = pre.len;
    let moov_b = begin_box(pre, "moov");
    append_mvhd_v0(pre, 48000, 2048);

    // Non-audio video track (must be stripped after hdlr!="soun")
    let v_trak = begin_box(pre, "trak");
    append_tkhd_v0(pre, 1, 2048);
    let v_mdia = begin_box(pre, "mdia");
    append_mdhd_v0(pre, 90000, 3840);
    append_hdlr(pre, "vide", "VideoTrack");
    let v_minf = begin_box(pre, "minf");
    let v_stbl = begin_box(pre, "stbl");
    end_box(pre, v_stbl);
    end_box(pre, v_minf);
    end_box(pre, v_mdia);
    end_box(pre, v_trak);

    // Audio track (track 2) with edts, dinf, and ctts that should all be stripped
    let a_trak = begin_box(pre, "trak");
    append_tkhd_v0(pre, 2, 2048);
    let edts_b = begin_box(pre, "edts");
    for i in 0..16 { pre.push(0); }
    end_box(pre, edts_b);
    let a_mdia = begin_box(pre, "mdia");
    append_mdhd_v0(pre, 48000, 2048);
    append_hdlr(pre, "soun", "AudioTrack");
    let a_minf = begin_box(pre, "minf");
    let smhd_b = begin_box(pre, "smhd");
    append_fullbox_hdr(pre, 0, 0);
    push_be_u32(pre, 0);
    end_box(pre, smhd_b);
    let dinf_b = begin_box(pre, "dinf");
    for i in 0..12 { pre.push(0); }
    end_box(pre, dinf_b);
    let a_stbl = begin_box(pre, "stbl");
    let asc48: u8[2] = [0x11, 0x90];
    append_stsd_mp4a(pre, 2, 48000, asc48);
    let _co_patch = append_stbl_two_samples(pre, "AAC0", "AAC1");
    let ctts_b = begin_box(pre, "ctts");
    append_fullbox_hdr(pre, 0, 0);
    push_be_u32(pre, 1);
    push_be_u32(pre, 2);
    push_be_u32(pre, 0);
    end_box(pre, ctts_b);
    end_box(pre, a_stbl);
    end_box(pre, a_minf);
    end_box(pre, a_mdia);
    end_box(pre, a_trak);

    // Huge >512 KiB udta -> meta -> ilst -> covr artwork box streamed in chunks
    let art_bytes: i64 = 600_000;
    let covr_len:  i64 = 8 + art_bytes;
    let ilst_len:  i64 = 8 + covr_len;
    let meta_len:  i64 = 12 + ilst_len; // FullBox(12) + ilst
    let udta_len:  i64 = 8 + meta_len;

    let udta_start = pre.len;
    push_be_u32(pre, udta_len as! u32);
    pre.append("udta");
    push_be_u32(pre, meta_len as! u32);
    pre.append("meta");
    append_fullbox_hdr(pre, 0, 0);
    push_be_u32(pre, ilst_len as! u32);
    pre.append("ilst");
    push_be_u32(pre, covr_len as! u32);
    pre.append("covr");

    let total_moov_len = (udta_start - moov_start) + udta_len;
    assert(total_moov_len > kometa::MP4_COMPACT_MOOV_DEFAULT_CAP);
    patch_be_u32(pre, moov_b, total_moov_len as! u32);

    var comp = kometa::mp4_moov_compactor_init(kometa::MP4_COMPACT_MOOV_DEFAULT_CAP);
    var compact_out: u8[..4096] = [];

    // Split prefix across odd boundary to exercise header reassembly across feed calls
    let used0, st0 = comp.feed(pre[..23], compact_out);
    assert(used0 == 23 && st0 == kometa::Mp4Status.NeedMore && comp.reject_reason == kometa::Mp4RejectReason.None);
    let used1, st1 = comp.feed(pre[23..], compact_out);
    assert(used1 == pre.len - 23 && st1 == kometa::Mp4Status.NeedMore && comp.reject_reason == kometa::Mp4RejectReason.None);

    var art_chunk: u8[4096] = [0xAA; 4096];
    var rem = art_bytes;
    while rem > 4096 {
        let u, st_art = comp.feed(art_chunk[..], compact_out);
        assert(u == 4096 && st_art == kometa::Mp4Status.NeedMore);
        rem -= 4096;
    }

    // Final chunk has remaining `covr` bytes PLUS trailing `mdat` bytes; feed must stop cleanly at `moov` end!
    var tail: u8[..4200] = [];
    for i in 0..rem { tail.push(0xAA); }
    let mdat_pos_in_tail = tail.len;
    let mdat_b = begin_box(tail, "mdat");
    tail.append("AAC0AAC1");
    end_box(tail, mdat_b);

    let used_last, st_last = comp.feed(tail, compact_out);
    assert(st_last == kometa::Mp4Status.Ok);
    assert(used_last == mdat_pos_in_tail);
    assert(comp.reject_reason == kometa::Mp4RejectReason.None);
    assert(compact_out.len > 0 && compact_out.len < 1024);

    // Verify compacted `moov` parses cleanly with track 2 intact and track 1 / udta stripped
    let cinfo, cst = kometa::mp4_parse(compact_out);
    assert(cst.ok() && cinfo.has_moov && cinfo.reject_reason == kometa::Mp4RejectReason.None);
    assert(cinfo.audio.found && cinfo.audio.is_aac() && cinfo.audio.track_id == 2);
    assert(cinfo.audio.sample_rate == 48000 && cinfo.audio.channels == 2);
    assert(cinfo.audio.stsz_sample_count == 2);

    // Also test top-level `moov` with size == 0 finalized via `finish()`
    var open_moov: u8[..512] = [];
    push_be_u32(open_moov, 0);
    open_moov.append("moov");
    append_mvhd_v0(open_moov, 48000, 1024);
    let otrk = begin_box(open_moov, "trak");
    append_tkhd_v0(open_moov, 5, 1024);
    let omdia = begin_box(open_moov, "mdia");
    append_mdhd_v0(open_moov, 48000, 1024);
    append_hdlr(open_moov, "soun", "OpenMoov");
    let ominf = begin_box(open_moov, "minf");
    let ostbl = begin_box(open_moov, "stbl");
    append_stsd_mp4a(open_moov, 2, 48000, asc48);
    let _oco = append_stbl_two_samples(open_moov, "OA0", "OA1");
    end_box(open_moov, ostbl);
    end_box(open_moov, ominf);
    end_box(open_moov, omdia);
    end_box(open_moov, otrk);

    comp.reset(kometa::MP4_COMPACT_MOOV_DEFAULT_CAP);
    compact_out.clear();
    let u_open, st_open = comp.feed(open_moov, compact_out);
    assert(u_open == open_moov.len && st_open == kometa::Mp4Status.NeedMore);
    assert(comp.finish(compact_out) == kometa::Mp4Status.Ok);
    let oinfo, ost = kometa::mp4_parse(compact_out);
    assert(ost.ok() && oinfo.audio.found && oinfo.audio.track_id == 5 && oinfo.audio.is_aac());
}

fn test_trun_stride_zero_and_seek_bounds() {
    // 1. Malformed fMP4 `trun` with stride == 0, default_size == 0, and huge sample_count
    //    (root cause of MP4 fuzzer timeout): must fail immediately without hanging.
    var bad_trun: u8[..1024] = [];
    append_ftyp(bad_trun, "ftyp", "iso5", 0x200, "iso5dash");
    let moov_b = begin_box(bad_trun, "moov");
    append_mvhd_v0(bad_trun, 48000, 0);
    let mvex_b = begin_box(bad_trun, "mvex");
    let trex_b = begin_box(bad_trun, "trex");
    append_fullbox_hdr(bad_trun, 0, 0);
    push_be_u32(bad_trun, 1);
    push_be_u32(bad_trun, 1);
    push_be_u32(bad_trun, 960);
    push_be_u32(bad_trun, 0);
    push_be_u32(bad_trun, 0);
    end_box(bad_trun, trex_b);
    end_box(bad_trun, mvex_b);
    end_box(bad_trun, moov_b);

    let moof_b = begin_box(bad_trun, "moof");
    let mfhd_b = begin_box(bad_trun, "mfhd");
    append_fullbox_hdr(bad_trun, 0, 0);
    push_be_u32(bad_trun, 1);
    end_box(bad_trun, mfhd_b);
    let traf_b = begin_box(bad_trun, "traf");
    let tfhd_b = begin_box(bad_trun, "tfhd");
    append_fullbox_hdr(bad_trun, 0, kometa::MP4_TFHD_DEFAULT_BASE_IS_MOOF);
    push_be_u32(bad_trun, 1);
    end_box(bad_trun, tfhd_b);
    let tfdt_b = begin_box(bad_trun, "tfdt");
    append_fullbox_hdr(bad_trun, 1, 0);
    push_be_u64(bad_trun, 0);
    end_box(bad_trun, tfdt_b);
    let trun_b = begin_box(bad_trun, "trun");
    append_fullbox_hdr(bad_trun, 0, 0x0000FF); // non-sample flags only -> stride == 0
    push_be_u32(bad_trun, 0xFFFF_0001);
    push_be_u32(bad_trun, 64);
    push_be_u32(bad_trun, 4);
    end_box(bad_trun, trun_b);
    end_box(bad_trun, traf_b);
    end_box(bad_trun, moof_b);
    let mdat_b = begin_box(bad_trun, "mdat");
    bad_trun.append("\xFC\xFF\xFE\x00");
    end_box(bad_trun, mdat_b);

    let binfo, bst = kometa::mp4_parse(bad_trun);
    assert(bst.ok() && binfo.has_moof);
    var bcur, bok = kometa::mp4_open_samples(bad_trun, binfo);
    assert(bok);
    assert(!kometa::mp4_seek_time_us(bcur, bad_trun, binfo, 25_000));
    assert(!kometa::mp4_seek_time_us(bcur, bad_trun, binfo, 0));
    let _, bnext_st = bcur.next(bad_trun);
    assert(bnext_st == kometa::Mp4Status.Invalid);

    // 2. Fragmented `trun` with stride == 0, non-zero default_size, and OOB sample_count -> fast O(1) fail;
    //    and valid multi-sample stride == 0 seek across samples (with dur > 0 and dur == 0).
    var cfrag: u8[..1024] = [];
    append_ftyp(cfrag, "ftyp", "iso5", 0, "iso5dash");
    let cmoov = begin_box(cfrag, "moov");
    append_mvhd_v0(cfrag, 48000, 0);
    end_box(cfrag, cmoov);
    let cmoof_s = cfrag.len;
    let cmoof = begin_box(cfrag, "moof");
    let ctraf = begin_box(cfrag, "traf");
    let ctfhd = begin_box(cfrag, "tfhd");
    append_fullbox_hdr(
        cfrag,
        0,
        kometa::MP4_TFHD_DEFAULT_BASE_IS_MOOF | kometa::MP4_TFHD_DEFAULT_DURATION | kometa::MP4_TFHD_DEFAULT_SIZE,
    );
    push_be_u32(cfrag, 1);
    push_be_u32(cfrag, 1000);
    push_be_u32(cfrag, 2);
    end_box(cfrag, ctfhd);
    let ctrun = begin_box(cfrag, "trun");
    append_fullbox_hdr(cfrag, 0, kometa::MP4_TRUN_DATA_OFFSET);
    push_be_u32(cfrag, 5);
    let c_doff = cfrag.len;
    push_be_u32(cfrag, 0);
    end_box(cfrag, ctrun);
    end_box(cfrag, ctraf);
    end_box(cfrag, cmoof);
    let cmdat = begin_box(cfrag, "mdat");
    patch_be_u32(cfrag, c_doff, (cfrag.len - cmoof_s) as! u32);
    cfrag.append("S0S1S2S3S4");
    end_box(cfrag, cmdat);

    let cinfo, cst = kometa::mp4_parse(cfrag);
    assert(cst.ok());
    var ccur, cok = kometa::mp4_open_samples(cfrag, cinfo);
    assert(cok);
    // Target 3500 ticks (~72_917 us at 48 kHz) -> sample 3 ("S3", dts=3000)
    assert(kometa::mp4_seek_time_us(ccur, cfrag, cinfo, 72_917));
    let cs3, css3 = ccur.next(cfrag);
    assert(css3.ok() && cs3.sample_idx == 3 && cs3.dts == 3000 && cs3.slice(cfrag) == "S3");

    // 2b. Fragmented `trun` with stride == 0, non-zero default_size, and OOB sample_count -> fast O(1) fail
    var oob_frag: u8[..1024] = [];
    append_ftyp(oob_frag, "ftyp", "iso5", 0, "iso5dash");
    let omoov = begin_box(oob_frag, "moov");
    append_mvhd_v0(oob_frag, 48000, 0);
    end_box(oob_frag, omoov);
    let omoof_s = oob_frag.len;
    let omoof = begin_box(oob_frag, "moof");
    let otraf = begin_box(oob_frag, "traf");
    let otfhd = begin_box(oob_frag, "tfhd");
    append_fullbox_hdr(
        oob_frag,
        0,
        kometa::MP4_TFHD_DEFAULT_BASE_IS_MOOF | kometa::MP4_TFHD_DEFAULT_DURATION | kometa::MP4_TFHD_DEFAULT_SIZE,
    );
    push_be_u32(oob_frag, 1);
    push_be_u32(oob_frag, 1000);
    push_be_u32(oob_frag, 2);
    end_box(oob_frag, otfhd);
    let otrun = begin_box(oob_frag, "trun");
    append_fullbox_hdr(oob_frag, 0, kometa::MP4_TRUN_DATA_OFFSET);
    push_be_u32(oob_frag, 0xFFFF_0001);
    let o_doff = oob_frag.len;
    push_be_u32(oob_frag, 0);
    end_box(oob_frag, otrun);
    end_box(oob_frag, otraf);
    end_box(oob_frag, omoof);
    let omdat = begin_box(oob_frag, "mdat");
    patch_be_u32(oob_frag, o_doff, (oob_frag.len - omoof_s) as! u32);
    oob_frag.append("S0S1");
    end_box(oob_frag, omdat);
    let oinfo, ost = kometa::mp4_parse(oob_frag);
    assert(ost.ok());
    var ocur, ook = kometa::mp4_open_samples(oob_frag, oinfo);
    assert(ook);
    assert(!kometa::mp4_seek_time_us(ocur, oob_frag, oinfo, 50_000_000));

    // 3. Regular MP4 with constant stsz and huge sample_count -> O(1) bounds reject on seek
    var big_stsz: u8[..1024] = [];
    append_ftyp(big_stsz, "ftyp", "isom", 0, "isom");
    let smoov = begin_box(big_stsz, "moov");
    append_mvhd_v0(big_stsz, 48000, 1000);
    let strk = begin_box(big_stsz, "trak");
    append_tkhd_v0(big_stsz, 1, 1000);
    let smdia = begin_box(big_stsz, "mdia");
    append_mdhd_v0(big_stsz, 2_000_000_000, 1000);
    append_hdlr(big_stsz, "soun", "Audio");
    let sminf = begin_box(big_stsz, "minf");
    let sstbl = begin_box(big_stsz, "stbl");
    let asc48: u8[2] = [0x11, 0x90];
    append_stsd_mp4a(big_stsz, 2, 48000, asc48);
    let sstts = begin_box(big_stsz, "stts");
    append_fullbox_hdr(big_stsz, 0, 0);
    push_be_u32(big_stsz, 1);
    push_be_u32(big_stsz, 0x7FFF_FFFF);
    push_be_u32(big_stsz, 1);
    end_box(big_stsz, sstts);
    let sstsc = begin_box(big_stsz, "stsc");
    append_fullbox_hdr(big_stsz, 0, 0);
    push_be_u32(big_stsz, 1);
    push_be_u32(big_stsz, 1);
    push_be_u32(big_stsz, 0x7FFF_FFFF);
    push_be_u32(big_stsz, 1);
    end_box(big_stsz, sstsc);
    let sstsz = begin_box(big_stsz, "stsz");
    append_fullbox_hdr(big_stsz, 0, 0);
    push_be_u32(big_stsz, 1); // constant size = 1 byte
    push_be_u32(big_stsz, 0x7FFF_FFFF);
    end_box(big_stsz, sstsz);
    let sstco = begin_box(big_stsz, "stco");
    append_fullbox_hdr(big_stsz, 0, 0);
    push_be_u32(big_stsz, 1);
    push_be_u32(big_stsz, 0);
    end_box(big_stsz, sstco);
    end_box(big_stsz, sstbl);
    end_box(big_stsz, sminf);
    end_box(big_stsz, smdia);
    end_box(big_stsz, strk);
    end_box(big_stsz, smoov);

    let sinfo, sst = kometa::mp4_parse(big_stsz);
    assert(sst.ok());
    var scur, sok = kometa::mp4_open_samples(big_stsz, sinfo);
    assert(sok);
    assert(!kometa::mp4_seek_time_us(scur, big_stsz, sinfo, 25_000));
}

fn main() {
    test_box_headers_and_ftyp();
    test_asc_and_esds_variants();
    test_regular_m4a_faststart_and_non_faststart();
    test_stz2_compact_sizes();
    test_fragmented_hls_init_and_segments();
    test_corrupt_truncated_and_rollback();
    test_edge_cases_and_multi_moof();
    test_opus_flac_mp3_codecs();
    test_mp4_seek_time_us_and_moov_probe();
    test_alac_and_wave_alac();
    test_ac3_and_eac3();
    test_pcm_variants();
    test_reject_reasons();
    test_moov_compactor_large_udta_covr();
    test_trun_stride_zero_and_seek_bounds();
    print("mp4 tests ok\n");
}
