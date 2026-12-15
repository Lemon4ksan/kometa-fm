// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: mkv audio tests ok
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

fn push_le_u16<B>(out: B&, v: u16) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
}

fn push_le_u32<B>(out: B&, v: u32) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 24) & 0xFF) as! u8);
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

fn append_block_hdr<B>(out: B&, track_num: u64, rel_tc: i16, flags: u8) {
    push_vint_u64(out, track_num);
    push_be_u16(out, rel_tc as! u16);
    out.push(flags);
}

fn append_alac_cookie<B>(out: B&, frame_len: u32, ch: u8, bps: u8, sr: u32) {
    push_be_u32(out, frame_len);
    out.push(0); // compatibleVersion
    out.push(bps);
    out.push(40); // pb
    out.push(10); // mb
    out.push(14); // kb
    out.push(ch);
    push_be_u16(out, 255); // maxRun
    push_be_u32(out, 4096); // maxFrameBytes
    push_be_u32(out, 192000); // avgBitRate
    push_be_u32(out, sr);
}

fn append_header_strip_encoding<B>(out: B&, prefix: const u8[:]) {
    let ces = begin_elem4(out, kometa::WEBM_ID_CONTENT_ENCODINGS);
    let ce = begin_elem4(out, kometa::WEBM_ID_CONTENT_ENCODING);
    push_elem_uint(out, kometa::WEBM_ID_CONTENT_ENC_ORDER, 0);
    push_elem_uint(out, kometa::WEBM_ID_CONTENT_ENC_SCOPE, 1);
    push_elem_uint(out, kometa::WEBM_ID_CONTENT_ENC_TYPE, 0);
    let cc = begin_elem4(out, kometa::WEBM_ID_CONTENT_COMPRESSION);
    push_elem_uint(out, kometa::WEBM_ID_CONTENT_COMP_ALGO, 3);
    push_elem_bytes(out, kometa::WEBM_ID_CONTENT_COMP_CFG, prefix);
    end_elem4(out, cc);
    end_elem4(out, ce);
    end_elem4(out, ces);
}

fn build_single_track_mkv<B>(
    out:        B&,
    codec_id:   const u8[:],
    sr_f64_bit: u64,
    out_sr_bit: u64,
    ch:         u64,
    bps:        u64,
    def_dur_ns: u64,
    priv_bytes: const u8[:],
    payload:    const u8[:],
) {
    append_ebml_header(out, "matroska");
    let seg = begin_elem4(out, kometa::WEBM_ID_SEGMENT);
    let info = begin_elem4(out, kometa::WEBM_ID_INFO);
    push_elem_uint(out, kometa::WEBM_ID_TIMECODE_SCALE, 1_000_000);
    end_elem4(out, info);

    let trks = begin_elem4(out, kometa::WEBM_ID_TRACKS);
    let te = begin_elem4(out, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(out, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(out, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(out, kometa::WEBM_ID_CODEC_ID, codec_id);
    if def_dur_ns > 0 {
        push_elem_uint(out, kometa::WEBM_ID_DEFAULT_DURATION, def_dur_ns);
    }
    if sr_f64_bit != 0 || out_sr_bit != 0 || ch > 0 || bps > 0 {
        let aud = begin_elem4(out, kometa::WEBM_ID_AUDIO);
        if sr_f64_bit != 0 {
            push_elem_f64_bits(out, kometa::WEBM_ID_SAMPLING_FREQ, sr_f64_bit);
        }
        if out_sr_bit != 0 {
            push_elem_f64_bits(out, kometa::WEBM_ID_OUT_SAMPLING_FREQ, out_sr_bit);
        }
        if ch > 0 {
            push_elem_uint(out, kometa::WEBM_ID_CHANNELS, ch);
        }
        if bps > 0 {
            push_elem_uint(out, kometa::WEBM_ID_BIT_DEPTH, bps);
        }
        end_elem4(out, aud);
    }
    if priv_bytes.len > 0 {
        push_elem_bytes(out, kometa::WEBM_ID_CODEC_PRIVATE, priv_bytes);
    }
    end_elem4(out, te);
    end_elem4(out, trks);

    let cl = begin_elem4(out, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(out, kometa::WEBM_ID_TIMECODE, 0);
    var blk: u8[..128] = [];
    append_block_hdr(blk, 1, 0, 0x80);
    blk.append(payload);
    push_elem_bytes(out, kometa::WEBM_ID_SIMPLE_BLOCK, blk);
    end_elem4(out, cl);
    end_elem4(out, seg);
}

fn test_ac3_eac3_mp3_and_mp2() {
    // 1. A_AC3 (48kHz, 6ch) + BSID variants
    var ac3: u8[..512] = [];
    build_single_track_mkv(ac3, "A_AC3", 0x40E7_7000_0000_0000, 0, 6, 0, 32_000_000, "", "AC3_PKT");
    let i_ac3, st_ac3 = kometa::webm_parse(ac3);
    assert(st_ac3.ok() && i_ac3.doc_type == kometa::WebmDocType.Matroska);
    assert(i_ac3.audio.codec == kometa::WebmAudioCodec.Ac3);
    assert(i_ac3.audio.sample_rate == 48000 && i_ac3.audio.channels == 6);
    assert(i_ac3.audio.codec_private_bytes(ac3).len == 0);
    var c_ac3, ok_ac3 = kometa::webm_open_clusters(ac3, i_ac3);
    assert(ok_ac3);
    let s_ac3, ss_ac3 = c_ac3.next(ac3);
    assert(ss_ac3.ok() && s_ac3.slice(ac3) == "AC3_PKT" && s_ac3.duration_ns == 32_000_000);

    var bsid9: u8[..512] = [];
    build_single_track_mkv(bsid9, "A_AC3/BSID9", 0x40E5_8880_0000_0000, 0, 2, 0, 0, "", "B9");
    let i_b9, st_b9 = kometa::webm_parse(bsid9);
    assert(st_b9.ok() && i_b9.audio.codec == kometa::WebmAudioCodec.Ac3 && i_b9.audio.sample_rate == 44100);

    var bsid10: u8[..512] = [];
    build_single_track_mkv(bsid10, "A_AC3/BSID10", 0x40DF_4000_0000_0000, 0, 2, 0, 0, "", "B10");
    let i_b10, st_b10 = kometa::webm_parse(bsid10);
    assert(st_b10.ok() && i_b10.audio.codec == kometa::WebmAudioCodec.Ac3 && i_b10.audio.sample_rate == 32000);

    // 2. A_EAC3 (48kHz, 8ch) + BlockGroup ReferenceBlock (non-keyframe)
    var eac3: u8[..512] = [];
    append_ebml_header(eac3, "matroska");
    let seg = begin_elem4(eac3, kometa::WEBM_ID_SEGMENT);
    let trks = begin_elem4(eac3, kometa::WEBM_ID_TRACKS);
    let te = begin_elem4(eac3, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(eac3, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(eac3, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(eac3, kometa::WEBM_ID_CODEC_ID, "A_EAC3");
    let aud = begin_elem4(eac3, kometa::WEBM_ID_AUDIO);
    push_elem_f64_bits(eac3, kometa::WEBM_ID_SAMPLING_FREQ, 0x40E7_7000_0000_0000);
    push_elem_uint(eac3, kometa::WEBM_ID_CHANNELS, 8);
    end_elem4(eac3, aud);
    end_elem4(eac3, te);
    end_elem4(eac3, trks);
    let cl = begin_elem4(eac3, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(eac3, kometa::WEBM_ID_TIMECODE, 100);
    let bg = begin_elem4(eac3, kometa::WEBM_ID_BLOCK_GROUP);
    var eb: u8[..32] = [];
    append_block_hdr(eb, 1, 5, 0x00);
    eb.append("EAC3_PKT");
    push_elem_bytes(eac3, kometa::WEBM_ID_BLOCK, eb);
    push_elem_uint(eac3, kometa::WEBM_ID_BLOCK_DURATION, 15);
    push_elem_sint(eac3, kometa::WEBM_ID_REFERENCE_BLOCK, -15);
    end_elem4(eac3, bg);
    end_elem4(eac3, cl);
    end_elem4(eac3, seg);

    let i_e, st_e = kometa::webm_parse(eac3);
    assert(st_e.ok() && i_e.audio.codec == kometa::WebmAudioCodec.Eac3 && i_e.audio.channels == 8);
    var c_e, ok_e = kometa::webm_open_clusters(eac3, i_e);
    assert(ok_e);
    let s_e, ss_e = c_e.next(eac3);
    assert(ss_e.ok() && s_e.slice(eac3) == "EAC3_PKT");
    assert(s_e.time_ns == 105_000_000 && s_e.duration_ns == 15_000_000 && !s_e.keyframe);

    // 3. A_MPEG/L3 and A_MPEG/L2
    var mp3: u8[..512] = [];
    build_single_track_mkv(mp3, "A_MPEG/L3", 0x40E5_8880_0000_0000, 0, 2, 0, 26_122_449, "", "MP3_FR");
    let i_mp3, st_mp3 = kometa::webm_parse(mp3);
    assert(st_mp3.ok() && i_mp3.audio.codec == kometa::WebmAudioCodec.Mp3);
    assert(i_mp3.audio.sample_rate == 44100 && i_mp3.audio.channels == 2);
    var c_mp3, _ = kometa::webm_open_clusters(mp3, i_mp3);
    let s_mp3, ss_mp3 = c_mp3.next(mp3);
    assert(ss_mp3.ok() && s_mp3.slice(mp3) == "MP3_FR");

    var mp2: u8[..512] = [];
    build_single_track_mkv(mp2, "A_MPEG/L2", 0x40E7_7000_0000_0000, 0, 2, 0, 0, "", "MP2_FR");
    let i_mp2, st_mp2 = kometa::webm_parse(mp2);
    assert(st_mp2.ok() && i_mp2.audio.codec == kometa::WebmAudioCodec.Mp2);
}

fn test_aac_with_and_without_codec_private() {
    // 1. A_AAC with explicit 2-byte CodecPrivate (AOT=2, 44100 Hz, 2ch) and omitted <Audio> SR/ch
    var aac_priv: u8[..512] = [];
    let asc2: u8[2] = [0x12, 0x10];
    build_single_track_mkv(aac_priv, "A_AAC", 0, 0, 0, 0, 0, asc2[..], "AAC_LC");
    let i_a1, st_a1 = kometa::webm_parse(aac_priv);
    assert(st_a1.ok() && i_a1.audio.codec == kometa::WebmAudioCodec.Aac);
    assert(i_a1.audio.sample_rate == 44100 && i_a1.audio.channels == 2);
    assert(i_a1.audio.aac.valid && !i_a1.audio.aac.synthesized && i_a1.audio.aac.object_type == 2);
    let got_asc1 = i_a1.audio.aac_asc_bytes();
    assert(got_asc1.len == 2 && got_asc1[0] == 0x12 && got_asc1[1] == 0x10);

    // 2. A_AAC with explicit HE-AAC v2 SBR+PS CodecPrivate (0x2B7 + 0x548 extensions)
    var aac_ps: u8[..512] = [];
    let asc_ps: u8[7] = [0x13, 0x08, 0x56, 0xE5, 0x9D, 0x48, 0x80];
    build_single_track_mkv(aac_ps, "A_AAC", 0, 0, 0, 0, 0, asc_ps[..], "AAC_PS");
    let i_ps, st_ps = kometa::webm_parse(aac_ps);
    assert(st_ps.ok() && i_ps.audio.aac.valid && i_ps.audio.aac.is_sbr && i_ps.audio.aac.is_ps);
    assert(i_ps.audio.aac.sample_rate == 48000 && i_ps.audio.aac.ext_sample_rate == 48000);
    assert(i_ps.audio.sample_rate == 48000 && i_ps.audio.channels == 1);

    // 3. Bare A_AAC without CodecPrivate MUST fail
    var aac_nopriv: u8[..512] = [];
    build_single_track_mkv(aac_nopriv, "A_AAC", 0x40E5_8880_0000_0000, 0, 2, 0, 0, "", "BAD");
    let _, st_np = kometa::webm_parse(aac_nopriv);
    assert(!st_np.ok());

    // 4. Legacy A_AAC/MPEG4/LC without CodecPrivate -> synthesized 2-byte ASC [0x12, 0x10]
    var aac_m4_lc: u8[..512] = [];
    build_single_track_mkv(aac_m4_lc, "A_AAC/MPEG4/LC", 0x40E5_8880_0000_0000, 0, 2, 0, 0, "", "SYN_LC");
    let i_lc, st_lc = kometa::webm_parse(aac_m4_lc);
    assert(st_lc.ok() && i_lc.audio.aac.valid && i_lc.audio.aac.synthesized);
    assert(!i_lc.audio.aac.is_sbr && !i_lc.audio.aac.is_mpeg2 && i_lc.audio.aac.object_type == 2);
    let syn_lc = i_lc.audio.aac_asc_bytes();
    assert(syn_lc.len == 2 && syn_lc[0] == 0x12 && syn_lc[1] == 0x10);

    // 5. Legacy A_AAC/MPEG4/LC/SBR without CodecPrivate -> synthesized 5-byte SBR ASC
    var aac_sbr: u8[..512] = [];
    build_single_track_mkv(
        aac_sbr, "A_AAC/MPEG4/LC/SBR", 0x40D7_7000_0000_0000, 0x40E7_7000_0000_0000, 2, 0, 0, "", "SYN_SBR",
    );
    let i_sbr, st_sbr = kometa::webm_parse(aac_sbr);
    assert(st_sbr.ok() && i_sbr.audio.aac.valid && i_sbr.audio.aac.synthesized && i_sbr.audio.aac.is_sbr);
    assert(i_sbr.audio.aac.sample_rate == 48000 && i_sbr.audio.aac.ext_sample_rate == 48000);
    let syn_sbr = i_sbr.audio.aac_asc_bytes();
    assert(syn_sbr.len == 5);
    let parsed_syn, ok_psyn = kometa::webm_parse_aac_asc(syn_sbr);
    assert(ok_psyn && parsed_syn.is_sbr && parsed_syn.ext_sample_rate == 48000 && parsed_syn.channels == 2);

    // 6. Legacy A_AAC/MPEG2/LC/SBR without CodecPrivate & custom SR synthesis check
    var aac_m2: u8[..512] = [];
    build_single_track_mkv(aac_m2, "A_AAC/MPEG2/LC/SBR", 0, 0x40E7_7000_0000_0000, 2, 0, 0, "", "M2_SBR");
    let i_m2, st_m2 = kometa::webm_parse(aac_m2);
    assert(st_m2.ok() && i_m2.audio.aac.is_mpeg2 && i_m2.audio.aac.is_sbr && i_m2.audio.sample_rate == 48000);

    let custom_asc, ok_cust = kometa::webm_synthesize_aac_asc(2, 22000, 0, 8, false);
    assert(ok_cust && custom_asc.sampling_freq_index == 15 && custom_asc.sample_rate == 22000 && custom_asc.channels == 8);
    let parsed_cust, ok_pcust = kometa::webm_parse_aac_asc(custom_asc.raw_bytes[..]);
    assert(ok_pcust && parsed_cust.sample_rate == 22000 && parsed_cust.channels == 8);
    let _, bad_asc = kometa::webm_synthesize_aac_asc(2, 48000, 0, 7, false);
    assert(!bad_asc);
}

fn test_alac_pcm_and_ms_acm() {
    // 1. A_ALAC with raw 24-byte cookie (SR/ch/bps omitted from <Audio>, populated from cookie)
    var alac_raw_priv: u8[..32] = [];
    append_alac_cookie(alac_raw_priv, 4096, 2, 24, 44100);
    var mkv_alac1: u8[..512] = [];
    build_single_track_mkv(mkv_alac1, "A_ALAC", 0, 0, 0, 0, 0, alac_raw_priv, "ALAC_RAW");
    let i_al1, st_al1 = kometa::webm_parse(mkv_alac1);
    assert(st_al1.ok() && i_al1.audio.codec == kometa::WebmAudioCodec.Alac);
    assert(i_al1.audio.sample_rate == 44100 && i_al1.audio.channels == 2 && i_al1.audio.bit_depth == 24);
    assert(i_al1.audio.alac_cookie_bytes(mkv_alac1) == alac_raw_priv);

    // 2. A_ALAC wrapped in QuickTime wave -> frma('alac') -> alac FullBox
    var alac_qt_priv: u8[..64] = [];
    push_be_u32(alac_qt_priv, 56);
    alac_qt_priv.append("wave");
    push_be_u32(alac_qt_priv, 12);
    alac_qt_priv.append("frma");
    alac_qt_priv.append("alac");
    push_be_u32(alac_qt_priv, 36);
    alac_qt_priv.append("alac");
    push_be_u32(alac_qt_priv, 0);
    append_alac_cookie(alac_qt_priv, 4096, 6, 16, 48000);

    var mkv_alac2: u8[..512] = [];
    build_single_track_mkv(mkv_alac2, "A_ALAC", 0, 0, 0, 0, 0, alac_qt_priv, "ALAC_QT");
    let i_al2, st_al2 = kometa::webm_parse(mkv_alac2);
    assert(st_al2.ok() && i_al2.audio.codec == kometa::WebmAudioCodec.Alac);
    assert(i_al2.audio.sample_rate == 48000 && i_al2.audio.channels == 6 && i_al2.audio.bit_depth == 16);
    assert(i_al2.audio.alac_cookie_bytes(mkv_alac2).len == 24);

    // Bad ALAC cookie (unsupported bit depth 12) must fail
    var bad_alac_priv: u8[..32] = [];
    append_alac_cookie(bad_alac_priv, 4096, 2, 12, 44100);
    var mkv_bad_al: u8[..512] = [];
    build_single_track_mkv(mkv_bad_al, "A_ALAC", 0, 0, 0, 0, 0, bad_alac_priv, "BAD");
    let _, st_bal = kometa::webm_parse(mkv_bad_al);
    assert(!st_bal.ok());

    // 3. A_PCM/INT/LIT, A_PCM/INT/BIG, A_PCM/FLOAT/IEEE (explicit 64-bit & default 32-bit)
    var pcm_lit: u8[..512] = [];
    build_single_track_mkv(pcm_lit, "A_PCM/INT/LIT", 0x40E7_7000_0000_0000, 0, 2, 16, 0, "", "PCM_LE");
    let i_pl, st_pl = kometa::webm_parse(pcm_lit);
    assert(st_pl.ok() && i_pl.audio.codec == kometa::WebmAudioCodec.Pcm);
    assert(!i_pl.audio.is_big_endian && !i_pl.audio.is_float && i_pl.audio.bit_depth == 16);

    var pcm_big: u8[..512] = [];
    build_single_track_mkv(pcm_big, "A_PCM/INT/BIG", 0x40F7_7000_0000_0000, 0, 2, 24, 0, "", "PCM_BE");
    let i_pb, st_pb = kometa::webm_parse(pcm_big);
    assert(st_pb.ok() && i_pb.audio.codec == kometa::WebmAudioCodec.Pcm);
    assert(i_pb.audio.is_big_endian && !i_pb.audio.is_float && i_pb.audio.sample_rate == 96000 && i_pb.audio.bit_depth == 24);

    var pcm_flt: u8[..512] = [];
    build_single_track_mkv(pcm_flt, "A_PCM/FLOAT/IEEE", 0x40E7_7000_0000_0000, 0, 2, 0, 0, "", "PCM_F32");
    let i_pf, st_pf = kometa::webm_parse(pcm_flt);
    assert(st_pf.ok() && i_pf.audio.codec == kometa::WebmAudioCodec.Pcm);
    assert(!i_pf.audio.is_big_endian && i_pf.audio.is_float && i_pf.audio.bit_depth == 32);

    var pcm_bad: u8[..512] = [];
    build_single_track_mkv(pcm_bad, "A_PCM/FLOAT/IEEE", 0x40E7_7000_0000_0000, 0, 2, 16, 0, "", "BAD");
    let _, st_pbad = kometa::webm_parse(pcm_bad);
    assert(!st_pbad.ok());

    // 4. A_MS/ACM: standard 18-byte WAVEFORMATEX and 44-byte WAVEFORMATEXTENSIBLE
    var wf18: u8[..32] = [];
    push_le_u16(wf18, 0x0055); // MPEG Layer-3
    push_le_u16(wf18, 2);
    push_le_u32(wf18, 44100);
    push_le_u32(wf18, 16000);
    push_le_u16(wf18, 1);
    push_le_u16(wf18, 16);
    push_le_u16(wf18, 0);

    var mkv_acm1: u8[..512] = [];
    build_single_track_mkv(mkv_acm1, "A_MS/ACM", 0x40E5_8880_0000_0000, 0, 2, 16, 0, wf18, "ACM_MP3");
    let i_m1, st_m1 = kometa::webm_parse(mkv_acm1);
    assert(st_m1.ok() && i_m1.audio.codec == kometa::WebmAudioCodec.MsAcm);
    assert(i_m1.audio.ms_acm.valid && i_m1.audio.ms_acm.format_tag == 0x0055);
    assert(i_m1.audio.waveformat_bytes(mkv_acm1).len == 18 && i_m1.audio.ms_acm_extra_bytes(mkv_acm1).len == 0);

    var wf_ext: u8[..64] = [];
    push_le_u16(wf_ext, 0xFFFE); // WAVE_FORMAT_EXTENSIBLE
    push_le_u16(wf_ext, 6);
    push_le_u32(wf_ext, 48000);
    push_le_u32(wf_ext, 864000);
    push_le_u16(wf_ext, 18);
    push_le_u16(wf_ext, 24);
    push_le_u16(wf_ext, 26); // cbSize = 22 + 4
    push_le_u16(wf_ext, 24); // valid_bits_per_sample
    push_le_u32(wf_ext, 0x3F); // channel_mask
    push_le_u16(wf_ext, 0x0003); // IEEE float subformat tag
    for i in 0..14 {
        wf_ext.push(kometa::WEBM_WAV_SUBFORMAT_TAIL[i]);
    }
    wf_ext.append("EXT4");

    var mkv_acm2: u8[..512] = [];
    build_single_track_mkv(mkv_acm2, "A_MS/ACM", 0, 0, 0, 0, 0, wf_ext, "ACM_EXT");
    let i_m2, st_m2 = kometa::webm_parse(mkv_acm2);
    assert(st_m2.ok() && i_m2.audio.codec == kometa::WebmAudioCodec.MsAcm);
    assert(i_m2.audio.sample_rate == 48000 && i_m2.audio.channels == 6 && i_m2.audio.bit_depth == 24);
    assert(i_m2.audio.ms_acm.raw_format_tag == 0xFFFE && i_m2.audio.ms_acm.format_tag == 0x0003);
    assert(i_m2.audio.ms_acm.valid_bits_per_sample == 24 && i_m2.audio.ms_acm.channel_mask == 0x3F);
    assert(i_m2.audio.ms_acm_extra_bytes(mkv_acm2) == "EXT4");

    // Bad A_MS/ACM (17-byte truncated WAVEFORMATEX) must fail
    var mkv_acm_bad: u8[..512] = [];
    build_single_track_mkv(mkv_acm_bad, "A_MS/ACM", 0, 0, 0, 0, 0, wf18[0..17], "BAD");
    let _, st_mbad = kometa::webm_parse(mkv_acm_bad);
    assert(!st_mbad.ok());
}

fn test_header_stripping_and_unsupported_encoding() {
    // 1. ContentCompAlgo == 3 (7-byte stripped ADTS prefix on A_AAC track)
    let strip_hdr: u8[7] = [0xFF, 0xF1, 0x50, 0x80, 0x02, 0x1F, 0xFC];
    let asc:       u8[2] = [0x12, 0x10];

    var mkv: u8[..512] = [];
    append_ebml_header(mkv, "matroska");
    let seg = begin_elem4(mkv, kometa::WEBM_ID_SEGMENT);
    let trks = begin_elem4(mkv, kometa::WEBM_ID_TRACKS);
    let te = begin_elem4(mkv, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(mkv, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(mkv, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(mkv, kometa::WEBM_ID_CODEC_ID, "A_AAC");
    push_elem_bytes(mkv, kometa::WEBM_ID_CODEC_PRIVATE, asc[..]);
    append_header_strip_encoding(mkv, strip_hdr[..]);
    end_elem4(mkv, te);
    end_elem4(mkv, trks);

    let cl = begin_elem4(mkv, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(mkv, kometa::WEBM_ID_TIMECODE, 0);
    var blk: u8[..32] = [];
    append_block_hdr(blk, 1, 0, 0x80);
    blk.append("BODY");
    push_elem_bytes(mkv, kometa::WEBM_ID_SIMPLE_BLOCK, blk);
    end_elem4(mkv, cl);
    end_elem4(mkv, seg);

    let info, st = kometa::webm_parse(mkv);
    assert(st.ok() && info.audio.has_header_stripping() && info.audio.header_strip_len == 7);
    var cur, ok_c = kometa::webm_open_clusters(mkv, info);
    assert(ok_c);
    let smp, st_s = cur.next(mkv);
    assert(st_s.ok() && smp.slice(mkv) == "BODY");

    var scratch: u8[64] = [0; 64];
    let pkt, ok_rec = kometa::webm_track_reconstruct_frame(info.audio, smp.slice(mkv), scratch[..]);
    assert(ok_rec && pkt.len == 11);
    assert(pkt[0] == 0xFF && pkt[6] == 0xFC && pkt[7..11] == "BODY");

    var tiny: u8[8] = [0; 8];
    let _, ok_small = kometa::webm_track_reconstruct_frame(info.audio, smp.slice(mkv), tiny[..]);
    assert(!ok_small);

    // Zero-copy passthrough when track has no header stripping
    let no_strip = kometa::WebmAudioTrack { .. };
    let raw_pkt, ok_raw = kometa::webm_track_reconstruct_frame(no_strip, smp.slice(mkv), tiny[..]);
    assert(ok_raw && raw_pkt == "BODY");

    // 2. Unsupported ContentCompAlgo == 0 (zlib) and ContentEncryption must fail closed
    var zlib_mkv: u8[..512] = [];
    append_ebml_header(zlib_mkv, "matroska");
    let zseg = begin_elem4(zlib_mkv, kometa::WEBM_ID_SEGMENT);
    let ztrks = begin_elem4(zlib_mkv, kometa::WEBM_ID_TRACKS);
    let zte = begin_elem4(zlib_mkv, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(zlib_mkv, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(zlib_mkv, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(zlib_mkv, kometa::WEBM_ID_CODEC_ID, "A_AC3");
    let zces = begin_elem4(zlib_mkv, kometa::WEBM_ID_CONTENT_ENCODINGS);
    let zce = begin_elem4(zlib_mkv, kometa::WEBM_ID_CONTENT_ENCODING);
    let zcc = begin_elem4(zlib_mkv, kometa::WEBM_ID_CONTENT_COMPRESSION);
    push_elem_uint(zlib_mkv, kometa::WEBM_ID_CONTENT_COMP_ALGO, 0);
    end_elem4(zlib_mkv, zcc);
    end_elem4(zlib_mkv, zce);
    end_elem4(zlib_mkv, zces);
    end_elem4(zlib_mkv, zte);
    end_elem4(zlib_mkv, ztrks);
    end_elem4(zlib_mkv, zseg);
    let _, st_zlib = kometa::webm_parse(zlib_mkv);
    assert(!st_zlib.ok());
}

fn test_lacing_cues_seeking_and_malformed_ebml() {
    // Multi-cluster Matroska with TimecodeScale = 500_000 (0.5ms/tick), Duration = 100 ticks (50ms)
    var mkv: u8[..2048] = [];
    append_ebml_header(mkv, "matroska");
    let seg = begin_elem4(mkv, kometa::WEBM_ID_SEGMENT);
    let seg_data_start = mkv.len;

    let info_el = begin_elem4(mkv, kometa::WEBM_ID_INFO);
    push_elem_uint(mkv, kometa::WEBM_ID_TIMECODE_SCALE, 500_000);
    push_elem_f64_bits(mkv, kometa::WEBM_ID_DURATION, 0x4059_0000_0000_0000); // 100.0
    end_elem4(mkv, info_el);

    let trks = begin_elem4(mkv, kometa::WEBM_ID_TRACKS);
    let te = begin_elem4(mkv, kometa::WEBM_ID_TRACK_ENTRY);
    push_elem_uint(mkv, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_elem_uint(mkv, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_elem_bytes(mkv, kometa::WEBM_ID_CODEC_ID, "A_AC3");
    push_elem_uint(mkv, kometa::WEBM_ID_DEFAULT_DURATION, 5_000_000);
    end_elem4(mkv, te);
    end_elem4(mkv, trks);

    // Cluster 0 @ t=0: Xiph lacing (3 frames: 260B, 4B, 3B) -> 0, 5ms, 10ms
    let cl0_off = mkv.len;
    let cl0 = begin_elem4(mkv, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(mkv, kometa::WEBM_ID_TIMECODE, 0);
    var xb: u8[..512] = [];
    append_block_hdr(xb, 1, 0, 0x82); // Xiph
    xb.push(2);
    push_xiph_len(xb, 260);
    push_xiph_len(xb, 4);
    for i in 0..260 { xb.push(0xAA); }
    xb.append("XIP1");
    xb.append("X2!");
    push_elem_bytes(mkv, kometa::WEBM_ID_SIMPLE_BLOCK, xb);
    end_elem4(mkv, cl0);

    // Cluster 1 @ t=40 (20ms): Fixed lacing (2 frames: "FX0", "FX1") -> 20ms, 25ms
    let cl1_off = mkv.len;
    let cl1 = begin_elem4(mkv, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(mkv, kometa::WEBM_ID_TIMECODE, 40);
    var fb: u8[..32] = [];
    append_block_hdr(fb, 1, 0, 0x84); // Fixed
    fb.push(1);
    fb.append("FX0FX1");
    push_elem_bytes(mkv, kometa::WEBM_ID_SIMPLE_BLOCK, fb);
    end_elem4(mkv, cl1);

    // Cluster 2 @ t=60 (30ms): EBML lacing (4 frames: 150B, 20B, 140B, 4B) -> 30, 35, 40, 45ms
    let cl2_off = mkv.len;
    let cl2 = begin_elem4(mkv, kometa::WEBM_ID_CLUSTER);
    push_elem_uint(mkv, kometa::WEBM_ID_TIMECODE, 60);
    var eb: u8[..512] = [];
    append_block_hdr(eb, 1, 0, 0x86); // EBML
    eb.push(3);
    push_vint_u64(eb, 150);
    push_vint_s64(eb, -130);
    push_vint_s64(eb, 120);
    for i in 0..150 { eb.push(0x11); }
    for i in 0..20 { eb.push(0x22); }
    for i in 0..140 { eb.push(0x33); }
    eb.append("E_4!");
    push_elem_bytes(mkv, kometa::WEBM_ID_SIMPLE_BLOCK, eb);
    end_elem4(mkv, cl2);

    // Cues indexing Cluster 0, 1, 2
    let cues_off = mkv.len;
    let cues = begin_elem4(mkv, kometa::WEBM_ID_CUES);
    let cp0 = begin_elem4(mkv, kometa::WEBM_ID_CUE_POINT);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_TIME, 0);
    let tp0 = begin_elem4(mkv, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_TRACK, 1);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_CLUSTER_POS, (cl0_off - seg_data_start) as! u64);
    end_elem4(mkv, tp0);
    end_elem4(mkv, cp0);

    let cp1 = begin_elem4(mkv, kometa::WEBM_ID_CUE_POINT);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_TIME, 40);
    let tp1 = begin_elem4(mkv, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_TRACK, 1);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_CLUSTER_POS, (cl1_off - seg_data_start) as! u64);
    end_elem4(mkv, tp1);
    end_elem4(mkv, cp1);

    let cp2 = begin_elem4(mkv, kometa::WEBM_ID_CUE_POINT);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_TIME, 60);
    let tp2 = begin_elem4(mkv, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_TRACK, 1);
    push_elem_uint(mkv, kometa::WEBM_ID_CUE_CLUSTER_POS, (cl2_off - seg_data_start) as! u64);
    end_elem4(mkv, tp2);
    end_elem4(mkv, cp2);
    end_elem4(mkv, cues);
    let cues_end = mkv.len;
    end_elem4(mkv, seg);

    let info, st = kometa::webm_parse(mkv);
    assert(st.ok() && info.duration_ms() == 50 && info.has_cues);

    var cur, ok_c = kometa::webm_open_clusters(mkv, info);
    assert(ok_c);
    assert(kometa::webm_seek_time_ns(cur, mkv, info, 24_000_000));
    let k1, sk1 = cur.next(mkv);
    assert(sk1.ok() && k1.slice(mkv) == "FX0" && k1.time_ns == 20_000_000);

    assert(kometa::webm_seek_time_ns(cur, mkv, info, 36_000_000));
    let k2, sk2 = cur.next(mkv);
    assert(sk2.ok() && k2.data.len() == 20 && k2.time_ns == 35_000_000 && k2.lacing == kometa::WebmLacing.Ebml);

    assert(kometa::webm_seek_time_ns(cur, mkv, info, 60_000_000));
    let _, sk_end = cur.next(mkv);
    assert(sk_end == kometa::WebmStatus.End);

    let found_cl1, ok_f1 = kometa::webm_find_cue_cluster_offset_in_file(
        mkv[cues_off..cues_end], 1, seg_data_start, 50, mkv.len,
    );
    assert(ok_f1 && found_cl1 == cl1_off);

    // Incremental cursor preserves scan progress on NeedMore
    var icur, _ = kometa::webm_open_clusters(mkv, info);
    let part = mkv[0..cl1_off + 8];
    let _, si0 = icur.next_incremental(part);
    assert(si0.ok()); // Xiph frame 0
    let _, si1 = icur.next_incremental(part);
    assert(si1.ok()); // Xiph frame 1
    let _, si2 = icur.next_incremental(part);
    assert(si2.ok()); // Xiph frame 2
    let _, si_more = icur.next_incremental(part);
    assert(si_more == kometa::WebmStatus.NeedMore);
    let si_rec, st_rec = icur.next_incremental(mkv);
    assert(st_rec.ok() && si_rec.slice(mkv) == "FX0");

    // Malformed EBML negative cases
    let _, st_empty = kometa::webm_parse("");
    assert(st_empty == kometa::WebmStatus.NeedMore);
    let _, st_trunc = kometa::webm_parse(mkv[0..8]);
    assert(st_trunc == kometa::WebmStatus.NeedMore);
    let bad_ebml: u8[6] = [0x1A, 0x45, 0xDF, 0xA3, 0xFF, 0x00]; // unknown-size EBML header
    let _, st_unk_ebml = kometa::webm_parse(bad_ebml[..]);
    assert(st_unk_ebml == kometa::WebmStatus.Invalid);
    let bad_vint0: u8[4] = [0x00, 0x81, 0x00, 0x00];
    let _, st_v0 = kometa::webm_parse(bad_vint0[..]);
    assert(st_v0 == kometa::WebmStatus.Invalid);
}

fn main() {
    test_ac3_eac3_mp3_and_mp2();
    test_aac_with_and_without_codec_private();
    test_alac_pcm_and_ms_acm();
    test_header_stripping_and_unsupported_encoding();
    test_lacing_cues_seeking_and_malformed_ebml();
    print("mkv audio tests ok\n");
}
