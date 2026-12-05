// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: codec bitreader tests ok
import std;
import kometa_codec from "..";

struct BitPacker {
    buf:     u8[..128] = [],
    cur:     u8        = 0,
    bit_len: i32       = 0,
}

fn bp_push_bits(p: BitPacker&, val: u32, n: i32) {
    assert(n >= 0 && n <= 32);
    var i = n - 1;
    while i >= 0 {
        let bit = ((val >> (i as! u32)) & 1) as! u8;
        p.cur = (p.cur << 1) | bit;
        p.bit_len += 1;
        if p.bit_len == 8 {
            assert(p.buf.len < p.buf.cap);
            p.buf.push(p.cur);
            p.cur = 0;
            p.bit_len = 0;
        }
        i -= 1;
    }
}

fn bp_push_unary(p: BitPacker&, zeros: u32) {
    var rem = zeros;
    while rem >= 32 {
        bp_push_bits(p, 0, 32);
        rem -= 32;
    }
    if rem > 0 {
        bp_push_bits(p, 0, rem as! i32);
    }
    bp_push_bits(p, 1, 1);
}

fn bp_flush_zero_pad(p: BitPacker&) {
    if p.bit_len > 0 {
        let pad_bits = 8 - p.bit_len;
        p.cur <<= (pad_bits as! u8);
        assert(p.buf.len < p.buf.cap);
        p.buf.push(p.cur);
        p.cur = 0;
        p.bit_len = 0;
    }
}

fn make_ogg_page(segs: u8, body: const u8[:], out: u8[..64]&) {
    out.clear();
    out.append("OggS");
    for _ in 4..26 {
        out.push(0);
    }
    out.push(segs);
    let seg_count: i64 = segs;
    for _ in 0..seg_count {
        out.push(body.len as! u8);
    }
    out.append(body);
}

fn test_types_and_detect_format() {
    // Contract helpers and default struct values.
    assert(kometa_codec::codec_ok(kometa_codec::CodecError.None));
    assert(!kometa_codec::codec_ok(kometa_codec::CodecError.NeedMoreInput));
    assert(!kometa_codec::codec_ok(kometa_codec::CodecError.CorruptedBitstream));

    let info = kometa_codec::AudioStreamInfo { .. };
    assert(info.format == kometa_codec::AudioFormat.Unknown);
    assert(info.sample_rate == 0 && info.channels == 0 && info.bits_per_sample == 0 && info.total_frames == 0);

    let res = kometa_codec::DecodeResult { .. };
    assert(res.bytes_consumed == 0 && res.frames_written == 0 && kometa_codec::codec_ok(res.err));

    let backend = kometa_codec::CodecBackend.PureGoose;
    assert(backend != kometa_codec::CodecBackend.SystemOs);

    // WAV: "RIFF" + 4 size bytes + "WAVE".
    let wav_hdr: u8[12] = ['R', 'I', 'F', 'F', 0x24, 0x00, 0x00, 0x00, 'W', 'A', 'V', 'E'];
    assert(kometa_codec::codec_detect_format(wav_hdr) == kometa_codec::AudioFormat.Wav);
    assert(kometa_codec::codec_detect_format(wav_hdr[..11]) == kometa_codec::AudioFormat.Unknown);
    let avi_hdr: u8[12] = ['R', 'I', 'F', 'F', 0x24, 0x00, 0x00, 0x00, 'A', 'V', 'I', ' '];
    assert(kometa_codec::codec_detect_format(avi_hdr) == kometa_codec::AudioFormat.Unknown);

    // FLAC: "fLaC".
    assert(kometa_codec::codec_detect_format("fLaC\x00\x00\x00\x22") == kometa_codec::AudioFormat.Flac);
    assert(kometa_codec::codec_detect_format("fLa") == kometa_codec::AudioFormat.Unknown);

    // OggOpus, OggVorbis, OggFlac (1-segment and 2-segment headers).
    var ogg: u8[..64] = [];
    make_ogg_page(1, "OpusHead\x01\x02", ogg);
    assert(kometa_codec::codec_detect_format(ogg) == kometa_codec::AudioFormat.OggOpus);
    assert(kometa_codec::codec_detect_format(ogg[..35]) == kometa_codec::AudioFormat.Unknown);

    make_ogg_page(2, "OpusHead", ogg);
    assert(kometa_codec::codec_detect_format(ogg) == kometa_codec::AudioFormat.OggOpus);

    make_ogg_page(1, "\x01vorbis\x00\x00\x00\x00", ogg);
    assert(kometa_codec::codec_detect_format(ogg) == kometa_codec::AudioFormat.OggVorbis);
    assert(kometa_codec::codec_detect_format(ogg[..34]) == kometa_codec::AudioFormat.Unknown);

    make_ogg_page(1, "\x7fFLAC\x01\x00", ogg);
    assert(kometa_codec::codec_detect_format(ogg) == kometa_codec::AudioFormat.OggFlac);
    assert(kometa_codec::codec_detect_format(ogg[..32]) == kometa_codec::AudioFormat.Unknown);

    make_ogg_page(1, "\x80theora", ogg);
    assert(kometa_codec::codec_detect_format(ogg) == kometa_codec::AudioFormat.Unknown);

    // MP3: ID3 prefix and raw MPEG Layer III sync words.
    assert(kometa_codec::codec_detect_format("ID3\x03\x00") == kometa_codec::AudioFormat.Mp3);
    let mp3_m1: u8[4] = [0xFF, 0xFB, 0x90, 0x00];
    assert(kometa_codec::codec_detect_format(mp3_m1) == kometa_codec::AudioFormat.Mp3);
    let mp3_m1_crc: u8[2] = [0xFF, 0xFA];
    assert(kometa_codec::codec_detect_format(mp3_m1_crc) == kometa_codec::AudioFormat.Mp3);
    let mp3_m2: u8[2] = [0xFF, 0xF3];
    assert(kometa_codec::codec_detect_format(mp3_m2) == kometa_codec::AudioFormat.Mp3);
    let mp3_m25: u8[2] = [0xFF, 0xE3];
    assert(kometa_codec::codec_detect_format(mp3_m25) == kometa_codec::AudioFormat.Mp3);

    // Rejected non-MP3 sync headers (reserved version 0xEB, Layer II 0xFD).
    let bad_ver: u8[2] = [0xFF, 0xEB];
    assert(kometa_codec::codec_detect_format(bad_ver) == kometa_codec::AudioFormat.Unknown);
    let layer2: u8[2] = [0xFF, 0xFD];
    assert(kometa_codec::codec_detect_format(layer2) == kometa_codec::AudioFormat.Unknown);

    // AAC ADTS: 0xFF 0xF1 (MPEG-4), 0xFF 0xF9 (MPEG-2), plus CRC variants 0xF0 / 0xF8.
    let adts_m4:     u8[2] = [0xFF, 0xF1];
    let adts_m2:     u8[2] = [0xFF, 0xF9];
    let adts_m4_crc: u8[2] = [0xFF, 0xF0];
    let adts_m2_crc: u8[2] = [0xFF, 0xF8];
    assert(kometa_codec::codec_detect_format(adts_m4) == kometa_codec::AudioFormat.AacAdts);
    assert(kometa_codec::codec_detect_format(adts_m2) == kometa_codec::AudioFormat.AacAdts);
    assert(kometa_codec::codec_detect_format(adts_m4_crc) == kometa_codec::AudioFormat.AacAdts);
    assert(kometa_codec::codec_detect_format(adts_m2_crc) == kometa_codec::AudioFormat.AacAdts);

    // Empty, short, and garbage inputs -> Unknown.
    assert(kometa_codec::codec_detect_format("") == kometa_codec::AudioFormat.Unknown);
    let one_ff: u8[1] = [0xFF];
    assert(kometa_codec::codec_detect_format(one_ff) == kometa_codec::AudioFormat.Unknown);
    assert(kometa_codec::codec_detect_format("ID") == kometa_codec::AudioFormat.Unknown);
    assert(kometa_codec::codec_detect_format("OggS") == kometa_codec::AudioFormat.Unknown);
    let garbage: u8[16] = [0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB];
    assert(kometa_codec::codec_detect_format(garbage) == kometa_codec::AudioFormat.Unknown);
}

fn test_endian_helpers() {
    let data: u8[8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF];
    assert(kometa_codec::codec_read_le_u16(data, 0) == 0x2301);
    assert(kometa_codec::codec_read_le_u16(data, 6) == 0xEFCD);
    assert(kometa_codec::codec_read_be_u16(data, 0) == 0x0123);
    assert(kometa_codec::codec_read_be_u16(data, 6) == 0xCDEF);

    assert(kometa_codec::codec_read_le_u32(data, 0) == 0x67452301);
    assert(kometa_codec::codec_read_le_u32(data, 4) == 0xEFCDAB89);
    assert(kometa_codec::codec_read_be_u32(data, 0) == 0x01234567);
    assert(kometa_codec::codec_read_be_u32(data, 4) == 0x89ABCDEF);

    // High-bit edge cases (no sign extension).
    let hi: u8[4] = [0xFF, 0x00, 0x80, 0x7F];
    assert(kometa_codec::codec_read_le_u16(hi, 0) == 0x00FF);
    assert(kometa_codec::codec_read_be_u16(hi, 0) == 0xFF00);
    assert(kometa_codec::codec_read_le_u32(hi, 0) == 0x7F8000FF);
    assert(kometa_codec::codec_read_be_u32(hi, 0) == 0xFF00807F);
}

fn test_bitreader_read_u32_buffers() {
    // 1-byte buffer: 0xA5 = 1010_0101.
    let b1: u8[1] = [0xA5];
    var r1 = kometa_codec::BitReader { .. };
    assert(kometa_codec::br_bits_remaining(r1, b1) == 8);
    var v, ok = kometa_codec::br_read_u32(r1, b1, 0);
    assert(ok && v == 0 && kometa_codec::br_bits_remaining(r1, b1) == 8);
    v, ok = kometa_codec::br_read_u32(r1, b1, 1);
    assert(ok && v == 1 && kometa_codec::br_bits_remaining(r1, b1) == 7);
    v, ok = kometa_codec::br_read_u32(r1, b1, 3);
    assert(ok && v == 2 && kometa_codec::br_bits_remaining(r1, b1) == 4);
    v, ok = kometa_codec::br_read_u32(r1, b1, 4);
    assert(ok && v == 5 && kometa_codec::br_bits_remaining(r1, b1) == 0);
    v, ok = kometa_codec::br_read_u32(r1, b1, 1);
    assert(!ok && v == 0);

    // 3-byte buffer: [0xAB, 0xCD, 0xEF] -> 12b 0xABC, 5b 0x1B, 7b 0x6F.
    let b3: u8[3] = [0xAB, 0xCD, 0xEF];
    var r3 = kometa_codec::BitReader { .. };
    v, ok = kometa_codec::br_read_u32(r3, b3, 12);
    assert(ok && v == 0xABC && kometa_codec::br_bits_remaining(r3, b3) == 12);
    v, ok = kometa_codec::br_read_u32(r3, b3, 5);
    assert(ok && v == 0x1B && kometa_codec::br_bits_remaining(r3, b3) == 7);
    v, ok = kometa_codec::br_read_u32(r3, b3, 7);
    assert(ok && v == 0x6F && kometa_codec::br_bits_remaining(r3, b3) == 0);
    v, ok = kometa_codec::br_read_u32(r3, b3, 1);
    assert(!ok && v == 0);

    // 7-byte buffer (56 bits, exercises byte-by-byte refill path).
    let b7: u8[7] = [0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE];
    var r7 = kometa_codec::BitReader { .. };
    v, ok = kometa_codec::br_read_u32(r7, b7, 24);
    assert(ok && v == 0x123456 && kometa_codec::br_bits_remaining(r7, b7) == 32);
    v, ok = kometa_codec::br_read_u32(r7, b7, 32);
    assert(ok && v == 0x789ABCDE && kometa_codec::br_bits_remaining(r7, b7) == 0);
    v, ok = kometa_codec::br_read_u32(r7, b7, 1);
    assert(!ok && v == 0);

    // 8-byte buffer (64 bits, exercises 8-byte fast refill path).
    let b8: u8[8] = [0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE, 0xBA, 0xBE];
    var r8 = kometa_codec::BitReader { .. };
    v, ok = kometa_codec::br_read_u32(r8, b8, 31);
    assert(ok && v == 0x6F56DF77 && kometa_codec::br_bits_remaining(r8, b8) == 33);
    v, ok = kometa_codec::br_read_u32(r8, b8, 1);
    assert(ok && v == 1 && kometa_codec::br_bits_remaining(r8, b8) == 32);
    v, ok = kometa_codec::br_read_u32(r8, b8, 16);
    assert(ok && v == 0xCAFE && kometa_codec::br_bits_remaining(r8, b8) == 16);
    v, ok = kometa_codec::br_read_u32(r8, b8, 8);
    assert(ok && v == 0xBA && kometa_codec::br_bits_remaining(r8, b8) == 8);
    v, ok = kometa_codec::br_read_u32(r8, b8, 8);
    assert(ok && v == 0xBE && kometa_codec::br_bits_remaining(r8, b8) == 0);
    v, ok = kometa_codec::br_read_u32(r8, b8, 1);
    assert(!ok && v == 0);

    // 9-byte buffer (72 bits): aligned refill crossing and unaligned crossing.
    let b9: u8[9] = [0xF1, 0xE2, 0xD3, 0xC4, 0xB5, 0xA6, 0x97, 0x88, 0x79];
    var r9a = kometa_codec::BitReader { .. };
    v, ok = kometa_codec::br_read_u32(r9a, b9, 32);
    assert(ok && v == 0xF1E2D3C4);
    v, ok = kometa_codec::br_read_u32(r9a, b9, 32);
    assert(ok && v == 0xB5A69788);
    v, ok = kometa_codec::br_read_u32(r9a, b9, 8);
    assert(ok && v == 0x79 && kometa_codec::br_bits_remaining(r9a, b9) == 0);
    v, ok = kometa_codec::br_read_u32(r9a, b9, 1);
    assert(!ok);

    var r9b = kometa_codec::BitReader { .. };
    v, ok = kometa_codec::br_read_u32(r9b, b9, 1);
    assert(ok && v == 1);
    v, ok = kometa_codec::br_read_u32(r9b, b9, 31);
    assert(ok && v == 0x71E2D3C4);
    v, ok = kometa_codec::br_read_u32(r9b, b9, 24);
    assert(ok && v == 0xB5A697);
    v, ok = kometa_codec::br_read_u32(r9b, b9, 16);
    assert(ok && v == 0x8879 && kometa_codec::br_bits_remaining(r9b, b9) == 0);
    v, ok = kometa_codec::br_read_u32(r9b, b9, 1);
    assert(!ok);

    // 25-byte buffer (200 bits): all widths 0, 1, 3, 5, 7, 8, 12, 16, 24, 31, 32
    // spanning 3 full 8-byte refill boundaries + trailing byte.
    let widths: i32[19] = [0, 1, 3, 5, 7, 8, 12, 16, 24, 31, 32, 1, 3, 5, 7, 8, 12, 24, 1];
    let vals: u32[19] = [
        0,
        1,
        5,
        0x1A,
        0x5D,
        0xE3,
        0xB47,
        0x9C2E,
        0xA1B2C3,
        0x55AA33CC,
        0xF0E1D2C3,
        0,
        7,
        0x0D,
        0x7F,
        0x81,
        0x3E9,
        0x654321,
        1,
    ];
    var p = BitPacker { .. };
    for i in 0..19 {
        bp_push_bits(p, vals[i], widths[i]);
    }
    assert(p.bit_len == 0 && p.buf.len == 25);

    var r25 = kometa_codec::BitReader { .. };
    var expected_rem: i64 = 200;
    for i in 0..19 {
        v, ok = kometa_codec::br_read_u32(r25, p.buf, widths[i]);
        assert(ok && v == vals[i]);
        expected_rem -= widths[i] as i64;
        assert(kometa_codec::br_bits_remaining(r25, p.buf) == expected_rem);
    }
    v, ok = kometa_codec::br_read_u32(r25, p.buf, 1);
    assert(!ok && v == 0);
}

fn test_bitreader_signed() {
    let i32_min: i32 = -2147483647 - 1;
    let i32_max: i32 = 2147483647;

    let widths: i32[22] = [
        1, 1,
        5, 5, 5, 5, 5,
        16, 16, 16, 16, 16,
        24, 24, 24, 24, 24,
        32, 32, 32, 32, 32,
    ];
    let raw: u32[22] = [
        1, 0,
        0x10, 0x1F, 0x00, 0x01, 0x0F,
        0x8000, 0xFFFF, 0x0000, 0x0001, 0x7FFF,
        0x800000, 0xFFFFFF, 0x000000, 0x01E240, 0x7FFFFF,
        0x80000000, 0xFFFFFFFF, 0x00000000, 0x00000001, 0x7FFFFFFF,
    ];
    let expected: i32[22] = [
        -1, 0,
        -16, -1, 0, 1, 15,
        -32768, -1, 0, 1, 32767,
        -8388608, -1, 0, 123456, 8388607,
        i32_min, -1, 0, 1, i32_max,
    ];

    var p = BitPacker { .. };
    for i in 0..22 {
        bp_push_bits(p, raw[i], widths[i]);
    }
    bp_flush_zero_pad(p);

    var r = kometa_codec::BitReader { .. };
    for i in 0..22 {
        let sv, ok = kometa_codec::br_read_i32_signed(r, p.buf, widths[i]);
        assert(ok && sv == expected[i]);
    }
}

fn test_bitreader_unary_zeros() {
    // 1. Standalone aligned unary codes (0, 1, 7, 8, 63, 64, 65, 130 zeros)
    //    each immediately followed by `rice_param` bits.
    let cases_q:   u32[8] = [0, 1, 7, 8, 63, 64, 65, 130];
    let cases_k:   i32[8] = [4, 5, 4, 6, 4, 5, 7, 8];
    let cases_rem: u32[8] = [0x0B, 0x15, 0x0A, 0x2D, 0x09, 0x13, 0x5A, 0xC7];

    for i in 0..8 {
        var p = BitPacker { .. };
        bp_push_unary(p, cases_q[i]);
        bp_push_bits(p, cases_rem[i], cases_k[i]);
        bp_flush_zero_pad(p);

        var r = kometa_codec::BitReader { .. };
        let q, q_ok = kometa_codec::br_read_unary_zeros(r, p.buf);
        assert(q_ok && q == cases_q[i]);
        let rem, rem_ok = kometa_codec::br_read_u32(r, p.buf, cases_k[i]);
        assert(rem_ok && rem == cases_rem[i]);
    }

    // 2. Back-to-back stream combining all unary lengths + rice remainders unaligned
    //    across multiple 64-bit refills (total > 380 bits = 48+ bytes).
    var stream = BitPacker { .. };
    for i in 0..8 {
        bp_push_unary(stream, cases_q[i]);
        bp_push_bits(stream, cases_rem[i], cases_k[i]);
    }
    // Trailing sentinel with rice_param = 0.
    bp_push_unary(stream, 0);
    bp_flush_zero_pad(stream);

    var rs = kometa_codec::BitReader { .. };
    for i in 0..8 {
        let q, q_ok = kometa_codec::br_read_unary_zeros(rs, stream.buf);
        assert(q_ok && q == cases_q[i]);
        let rem, rem_ok = kometa_codec::br_read_u32(rs, stream.buf, cases_k[i]);
        assert(rem_ok && rem == cases_rem[i]);
    }
    let last_q, last_ok = kometa_codec::br_read_unary_zeros(rs, stream.buf);
    assert(last_ok && last_q == 0);

    // 3. Exact 63-zero 8-byte boundary check: [0..0, 0x01, 0xA5].
    let exact63: u8[9] = [0, 0, 0, 0, 0, 0, 0, 0x01, 0xA5];
    var r63 = kometa_codec::BitReader { .. };
    let q63, ok63 = kometa_codec::br_read_unary_zeros(r63, exact63);
    assert(ok63 && q63 == 63);
    assert(r63.bit_count == 0 && kometa_codec::br_bits_remaining(r63, exact63) == 8);
    let r63_hi, ok63_hi = kometa_codec::br_read_u32(r63, exact63, 4);
    let r63_lo, ok63_lo = kometa_codec::br_read_u32(r63, exact63, 4);
    assert(ok63_hi && r63_hi == 0x0A);
    assert(ok63_lo && r63_lo == 0x05);

    // 4. EOF failure when all remaining bits are 0.
    var r_empty = kometa_codec::BitReader { .. };
    let qe, oke = kometa_codec::br_read_unary_zeros(r_empty, "");
    assert(!oke && qe == 0);

    let z1: u8[1] = [0];
    var rz1 = kometa_codec::BitReader { .. };
    let qz1, okz1 = kometa_codec::br_read_unary_zeros(rz1, z1);
    assert(!okz1 && qz1 == 0);

    let z8: u8[8] = [0; 8];
    var rz8 = kometa_codec::BitReader { .. };
    let qz8, okz8 = kometa_codec::br_read_unary_zeros(rz8, z8);
    assert(!okz8 && qz8 == 0);

    let z19: u8[19] = [0; 19];
    var rz19 = kometa_codec::BitReader { .. };
    let qz19, okz19 = kometa_codec::br_read_unary_zeros(rz19, z19);
    assert(!okz19 && qz19 == 0);

    // Leading 1 followed by only zero bits -> first succeeds, second fails at EOF.
    let one_then_zeros: u8[2] = [0x80, 0x00];
    var r_otz = kometa_codec::BitReader { .. };
    let q_first, ok_first = kometa_codec::br_read_unary_zeros(r_otz, one_then_zeros);
    assert(ok_first && q_first == 0);
    let q_second, ok_second = kometa_codec::br_read_unary_zeros(r_otz, one_then_zeros);
    assert(!ok_second && q_second == 0);

    // Mid-byte trailing zeros in bit_buf with no more bytes in src.
    let hi_nib: u8[1] = [0xF0];
    var r_nib = kometa_codec::BitReader { .. };
    let nib, ok_nib = kometa_codec::br_read_u32(r_nib, hi_nib, 4);
    assert(ok_nib && nib == 0x0F);
    let q_tail, ok_tail = kometa_codec::br_read_unary_zeros(r_nib, hi_nib);
    assert(!ok_tail && q_tail == 0);
}

fn test_bitreader_align_and_counters() {
    let src: u8[10] = [0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xA9];
    var r = kometa_codec::BitReader { .. };

    assert(kometa_codec::br_bytes_consumed(r) == 0);
    assert(kometa_codec::br_bits_remaining(r, src) == 80);

    // Aligning when already byte-aligned is a no-op.
    kometa_codec::br_align_byte(r);
    assert(kometa_codec::br_bytes_consumed(r) == 0);
    assert(kometa_codec::br_bits_remaining(r, src) == 80);

    // Aligned byte read.
    var b, ok = kometa_codec::br_read_aligned_u8(r, src);
    assert(ok && b == 0x10);
    assert(kometa_codec::br_bytes_consumed(r) == 1);
    assert(kometa_codec::br_bits_remaining(r, src) == 72);

    // Read 3 bits from 0x21 (0010_0001 -> 001 = 1), align discards 5 bits.
    var v, vok = kometa_codec::br_read_u32(r, src, 3);
    assert(vok && v == 1);
    assert(kometa_codec::br_bits_remaining(r, src) == 69);
    kometa_codec::br_align_byte(r);
    assert(kometa_codec::br_bytes_consumed(r) == 2);
    assert(kometa_codec::br_bits_remaining(r, src) == 64);

    // Second align is a no-op.
    kometa_codec::br_align_byte(r);
    assert(kometa_codec::br_bytes_consumed(r) == 2);
    assert(kometa_codec::br_bits_remaining(r, src) == 64);

    b, ok = kometa_codec::br_read_aligned_u8(r, src);
    assert(ok && b == 0x32);
    assert(kometa_codec::br_bytes_consumed(r) == 3);

    // Read 1 bit from 0x43 (0100_0011 -> 0), align discards 7 bits.
    v, vok = kometa_codec::br_read_u32(r, src, 1);
    assert(vok && v == 0);
    kometa_codec::br_align_byte(r);
    assert(kometa_codec::br_bytes_consumed(r) == 4);

    // Read 7 bits from 0x54 (0101_0100 -> 0x2A), align discards 1 bit.
    v, vok = kometa_codec::br_read_u32(r, src, 7);
    assert(vok && v == 0x2A);
    kometa_codec::br_align_byte(r);
    assert(kometa_codec::br_bytes_consumed(r) == 5);
    assert(kometa_codec::br_bits_remaining(r, src) == 40);

    // Read remaining 5 aligned bytes spanning the 8-byte refill boundary.
    let tail: u8[5] = [0x65, 0x76, 0x87, 0x98, 0xA9];
    for i in 0..5 {
        b, ok = kometa_codec::br_read_aligned_u8(r, src);
        assert(ok && b == tail[i]);
        assert(kometa_codec::br_bytes_consumed(r) == 6 + i);
        assert(kometa_codec::br_bits_remaining(r, src) == (4 - i) * 8);
    }

    // EOF aligned read fails closed.
    b, ok = kometa_codec::br_read_aligned_u8(r, src);
    assert(!ok && b == 0);
    assert(kometa_codec::br_bytes_consumed(r) == 10);
    assert(kometa_codec::br_bits_remaining(r, src) == 0);

    // Direct br_refill / br_peek_u32 / br_consume checks.
    var rp = kometa_codec::BitReader { .. };
    kometa_codec::br_refill(rp, src);
    assert(rp.bit_count == 64);
    assert(kometa_codec::br_peek_u32(rp, 0) == 0);
    assert(kometa_codec::br_peek_u32(rp, -1) == 0);
    assert(kometa_codec::br_peek_u32(rp, 33) == 0);
    assert(kometa_codec::br_peek_u32(rp, 8) == 0x10);
    assert(kometa_codec::br_peek_u32(rp, 32) == 0x10213243);
    assert(rp.bit_count == 64);
    kometa_codec::br_consume(rp, 0);
    kometa_codec::br_consume(rp, -5);
    assert(rp.bit_count == 64);
    kometa_codec::br_consume(rp, 8);
    assert(rp.bit_count == 56 && kometa_codec::br_peek_u32(rp, 8) == 0x21);
    kometa_codec::br_consume(rp, 64);
    assert(rp.bit_count == 0 && rp.bit_buf == 0);
}

fn test_bitreader_underflow_and_bounds() {
    let src: u8[2] = [0xAB, 0xCD];
    var r = kometa_codec::BitReader { .. };

    // Out-of-range n for br_read_u32 fails closed without mutating reader state.
    var v, ok = kometa_codec::br_read_u32(r, src, -1);
    assert(!ok && v == 0 && kometa_codec::br_bits_remaining(r, src) == 16);
    v, ok = kometa_codec::br_read_u32(r, src, -100);
    assert(!ok && v == 0 && kometa_codec::br_bits_remaining(r, src) == 16);
    v, ok = kometa_codec::br_read_u32(r, src, 33);
    assert(!ok && v == 0 && kometa_codec::br_bits_remaining(r, src) == 16);
    v, ok = kometa_codec::br_read_u32(r, src, 64);
    assert(!ok && v == 0 && kometa_codec::br_bits_remaining(r, src) == 16);

    // Out-of-range n for br_read_i32_signed (0, <0, >32) fails closed.
    var sv, sok = kometa_codec::br_read_i32_signed(r, src, 0);
    assert(!sok && sv == 0 && kometa_codec::br_bits_remaining(r, src) == 16);
    sv, sok = kometa_codec::br_read_i32_signed(r, src, -3);
    assert(!sok && sv == 0 && kometa_codec::br_bits_remaining(r, src) == 16);
    sv, sok = kometa_codec::br_read_i32_signed(r, src, 33);
    assert(!sok && sv == 0 && kometa_codec::br_bits_remaining(r, src) == 16);

    // Partial underflow: consume 4 bits (12 left), request 13 -> fails without losing the 12 bits.
    v, ok = kometa_codec::br_read_u32(r, src, 4);
    assert(ok && v == 0x0A && kometa_codec::br_bits_remaining(r, src) == 12);
    v, ok = kometa_codec::br_read_u32(r, src, 13);
    assert(!ok && v == 0 && kometa_codec::br_bits_remaining(r, src) == 12);
    sv, sok = kometa_codec::br_read_i32_signed(r, src, 13);
    assert(!sok && sv == 0 && kometa_codec::br_bits_remaining(r, src) == 12);
    v, ok = kometa_codec::br_read_u32(r, src, 12);
    assert(ok && v == 0xBCD && kometa_codec::br_bits_remaining(r, src) == 0);

    // Empty input slice checks.
    var re = kometa_codec::BitReader { .. };
    assert(kometa_codec::br_bits_remaining(re, "") == 0);
    v, ok = kometa_codec::br_read_u32(re, "", 0);
    assert(ok && v == 0);
    v, ok = kometa_codec::br_read_u32(re, "", 1);
    assert(!ok && v == 0);
    sv, sok = kometa_codec::br_read_i32_signed(re, "", 1);
    assert(!sok && sv == 0);
}

fn main() {
    test_types_and_detect_format();
    test_endian_helpers();
    test_bitreader_read_u32_buffers();
    test_bitreader_signed();
    test_bitreader_unary_zeros();
    test_bitreader_align_and_counters();
    test_bitreader_underflow_and_bounds();
    print("codec bitreader tests ok\n");
}
