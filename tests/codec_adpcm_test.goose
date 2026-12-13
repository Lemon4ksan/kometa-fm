// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: codec adpcm tests ok
import std;
import kometa_codec from "..";

inline fn abs_f32(x: f32) -> f32 {
    return if x < 0.0 { -x } else { x };
}

inline fn approx_eq_f32(a: f32, b: f32, tol: f32) -> bool {
    return abs_f32(a - b) <= tol;
}

fn push_u16_le(out: u8[>..]&, val: u16) {
    out.push((val & 0xFF) as! u8);
    out.push(((val >> 8) & 0xFF) as! u8);
}

fn push_u32_le(out: u8[>..]&, val: u32) {
    out.push((val & 0xFF) as! u8);
    out.push(((val >> 8) & 0xFF) as! u8);
    out.push(((val >> 16) & 0xFF) as! u8);
    out.push(((val >> 24) & 0xFF) as! u8);
}

fn push_u64_le(out: u8[>..]&, val: u64) {
    push_u32_le(out, (val & 0xFFFF_FFFF) as! u32);
    push_u32_le(out, (val >> 32) as! u32);
}

fn push_i16_le(out: u8[>..]&, val: i16) {
    push_u16_le(out, val as! u16);
}

fn push_u16_be(out: u8[>..]&, val: u16) {
    out.push(((val >> 8) & 0xFF) as! u8);
    out.push((val & 0xFF) as! u8);
}

fn push_u32_be(out: u8[>..]&, val: u32) {
    out.push(((val >> 24) & 0xFF) as! u8);
    out.push(((val >> 16) & 0xFF) as! u8);
    out.push(((val >> 8) & 0xFF) as! u8);
    out.push((val & 0xFF) as! u8);
}

fn push_i24_be(out: u8[>..]&, val: i32) {
    let u = val as! u32;
    out.push(((u >> 16) & 0xFF) as! u8);
    out.push(((u >> 8) & 0xFF) as! u8);
    out.push((u & 0xFF) as! u8);
}

fn push_i32_be(out: u8[>..]&, val: i32) {
    push_u32_be(out, val as! u32);
}

fn push_f80_rate(out: u8[>..]&, sr: u32) {
    // Emit IEEE-754 80-bit extended representation for integer sample rates > 0.
    var v:   u32 = sr;
    var msb: i32 = 31;
    while msb > 0 && ((v >> msb) & 1) == 0 {
        msb -= 1;
    }
    let exp:   u16 = (16383 + msb) as! u16;
    let shift: i32 = 63 - msb;
    let mant:  u64 = (v as u64) << shift;
    push_u16_be(out, exp);
    push_u32_be(out, (mant >> 32) as! u32);
    push_u32_be(out, (mant & 0xFFFF_FFFF) as! u32);
}

fn build_wav_ms_adpcm_header(
    out:         u8[>..]&,
    channels:    u16,
    sample_rate: u32,
    block_align: u16,
    spb:         u16,
    c1:          const i16[:],
    c2:          const i16[:],
    fact_frames: u32,
) {
    out.append("RIFF");
    push_u32_le(out, 0);
    out.append("WAVE");
    out.append("fmt ");
    let ncoef:   u16 = c1.len as! u16;
    let cb_size: u16 = 4 + ncoef * 4;
    push_u32_le(out, 18 + (cb_size as u32));
    push_u16_le(out, kometa_codec::WAV_FORMAT_ADPCM);
    push_u16_le(out, channels);
    push_u32_le(out, sample_rate);
    push_u32_le(out, sample_rate * block_align / spb);
    push_u16_le(out, block_align);
    push_u16_le(out, 4);
    push_u16_le(out, cb_size);
    push_u16_le(out, spb);
    push_u16_le(out, ncoef);
    for i in 0..c1.len {
        push_i16_le(out, c1[i]);
        push_i16_le(out, c2[i]);
    }
    if fact_frames > 0 {
        out.append("fact");
        push_u32_le(out, 4);
        push_u32_le(out, fact_frames);
    }
}

fn build_wav_ima_adpcm_header(
    out:         u8[>..]&,
    channels:    u16,
    sample_rate: u32,
    block_align: u16,
    spb:         u16,
    fact_frames: u32,
) {
    out.append("RIFF");
    push_u32_le(out, 0);
    out.append("WAVE");
    out.append("fmt ");
    push_u32_le(out, 20);
    push_u16_le(out, kometa_codec::WAV_FORMAT_IMA_ADPCM);
    push_u16_le(out, channels);
    push_u32_le(out, sample_rate);
    push_u32_le(out, sample_rate * block_align / spb);
    push_u16_le(out, block_align);
    push_u16_le(out, 4);
    push_u16_le(out, 2);
    push_u16_le(out, spb);
    if fact_frames > 0 {
        out.append("fact");
        push_u32_le(out, 4);
        push_u32_le(out, fact_frames);
    }
}

fn test_wav_ms_adpcm_mono_and_stereo() {
    // 1. Mono MS-ADPCM (2 blocks of 6 frames each -> fact clamps to 10 frames).
    var wav_m: u8[>..] = [];
    build_wav_ms_adpcm_header(
        wav_m,
        1,
        16000,
        9,
        6,
        kometa_codec::ADPCM_MS_STD_COEFF1[..],
        kometa_codec::ADPCM_MS_STD_COEFF2[..],
        10,
    );
    wav_m.append("data");
    push_u32_le(wav_m, 18);
    // Block 0: pred=0 (c1=256, c2=0), delta=256, s1=200, s2=100, nibbles [0x12, 0xF0]
    wav_m.push(0);
    push_i16_le(wav_m, 256);
    push_i16_le(wav_m, 200);
    push_i16_le(wav_m, 100);
    wav_m.push(0x12); // +1, +2
    wav_m.push(0xF0); // -1, 0
    // Block 1: pred=1 (c1=512, c2=-256), delta=16, s1=-100, s2=-200, nibbles [0x01, 0x00]
    wav_m.push(1);
    push_i16_le(wav_m, 16);
    push_i16_le(wav_m, -100);
    push_i16_le(wav_m, -200);
    wav_m.push(0x01);
    wav_m.push(0x00);

    var dec_m, err_m = kometa_codec::wav_init(wav_m);
    assert(err_m.ok());
    assert(dec_m.header.encoding == kometa_codec::WavSampleEncoding.MsAdpcm);
    assert(dec_m.header.have_fact);
    assert(dec_m.header.samples_per_block == 6);
    assert(dec_m.header.info.total_frames == 10);

    // Stream with small 4-frame output buffer to exercise block_frame_off and multi-block crossing.
    var seq_m: f32[10] = [0.0; 10];
    var got_m: i64     = 0;
    var off_m: i64     = 0;
    let stream_m = wav_m[dec_m.header.data_offset..];
    var tmp4: f32[4] = [0.0; 4];
    loop {
        let res = dec_m.decode_chunk(stream_m[off_m..], tmp4);
        assert(res.err.ok());
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            break;
        }
        for i in 0..res.frames_written {
            seq_m[got_m + i] = tmp4[i];
        }
        got_m += res.frames_written;
        off_m += res.bytes_consumed;
    }
    assert(got_m == 10);
    assert(off_m == 18);
    // Block 0: s2=100, s1=200, pred(200)=200+256=456, delta=256->230, pred(456)+2*230=916
    assert(approx_eq_f32(seq_m[0], 100.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(seq_m[1], 200.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(seq_m[2], 456.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(seq_m[3], 916.0 / 32768.0, 1e-6));
    // Block 1 starts at seq_m[6]: s2=-200, s1=-100
    assert(approx_eq_f32(seq_m[6], -200.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(seq_m[7], -100.0 / 32768.0, 1e-6));

    // Seek mid-block (frame 3) and across block boundary (frame 7), verify exact match vs sequential.
    let f3, off3, serr3 = dec_m.seek_to_frame(3);
    assert(serr3.ok() && f3 == 3 && off3 == 0);
    var seek_out: f32[7] = [0.0; 7];
    let sres3 = dec_m.decode_chunk(stream_m[off3..], seek_out);
    assert(sres3.err.ok() && sres3.frames_written == 7);
    for i in 0..7 {
        assert(seek_out[i] == seq_m[3 + i]);
    }
    let f7, off7, serr7 = dec_m.seek_to_frame(7);
    assert(serr7.ok() && f7 == 7 && off7 == 9);
    var one: f32[1] = [0.0];
    let sres7 = dec_m.decode_chunk(stream_m[off7..], one);
    assert(sres7.err.ok() && sres7.frames_written == 1 && one[0] == seq_m[7]);
    let feof, _, serreof = dec_m.seek_to_frame(999);
    assert(serreof.ok() && feof == 10);
    dec_m.flush();
    assert(dec_m.bytes_read == 0 && dec_m.frames_decoded == 0 && dec_m.block_frame_off == 0);

    // 2. Stereo MS-ADPCM with custom 2-entry coefficient table.
    const CUST_C1: i16[2] = [256, 384];
    const CUST_C2: i16[2] = [0, -128];
    var wav_s: u8[>..] = [];
    build_wav_ms_adpcm_header(wav_s, 2, 22050, 16, 4, CUST_C1[..], CUST_C2[..], 0);
    wav_s.append("data");
    push_u32_le(wav_s, 16);
    // Stereo block (14B header + 2B data = 16B -> 4 frames):
    wav_s.push(0); // predL=0
    wav_s.push(1); // predR=1
    push_i16_le(wav_s, 128);
    push_i16_le(wav_s, 64);
    push_i16_le(wav_s, 400);  // s1L
    push_i16_le(wav_s, -300); // s1R
    push_i16_le(wav_s, 200);  // s2L
    push_i16_le(wav_s, -100); // s2R
    wav_s.push(0x1F);         // frame 2: L=+1, R=-1
    wav_s.push(0x02);         // frame 3: L=0, R=+2

    var dec_s, err_s = kometa_codec::wav_init(wav_s);
    assert(err_s.ok());
    assert(dec_s.header.info.channels == 2);
    assert(dec_s.header.info.total_frames == 4);
    assert(dec_s.header.adpcm_coeffs.count == 2);
    var out_s: f32[8] = [0.0; 8];
    let res_s = dec_s.decode_chunk(wav_s[dec_s.header.data_offset..], out_s);
    assert(res_s.err.ok() && res_s.frames_written == 4 && res_s.bytes_consumed == 16);
    assert(approx_eq_f32(out_s[0], 200.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(out_s[1], -100.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(out_s[2], 400.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(out_s[3], -300.0 / 32768.0, 1e-6));
    // Frame 2: L = (400*256)/256 + 1*128 = 528; R = (-300*384 + (-100)*(-128))/256 - 1*64 = (-115200+12800)/256 - 64 = -400 - 64 = -464
    assert(approx_eq_f32(out_s[4], 528.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(out_s[5], -464.0 / 32768.0, 1e-6));
}

fn test_wav_ima_adpcm_mono_and_stereo() {
    // 1. Mono IMA-ADPCM: block_align=8 (4B hdr + 4B nibbles = 9 frames/blk), 1 full + 1 partial 6B block (5 frames).
    var wav_m: u8[>..] = [];
    build_wav_ima_adpcm_header(wav_m, 1, 8000, 8, 9, 0);
    wav_m.append("data");
    push_u32_le(wav_m, 14);
    // Block 0 (8B): pred=0, idx=10 (step=19), res=0; nibbles [0x01, 0x82, 0x00, 0x00]
    push_i16_le(wav_m, 0);
    wav_m.push(10);
    wav_m.push(0);
    wav_m.push(0x01); // low=1, high=0
    wav_m.push(0x82); // low=2, high=8
    wav_m.push(0x00);
    wav_m.push(0x00);
    // Partial Block 1 (6B -> 1 + 2*2 = 5 frames): pred=1000, idx=0, res=0, nibbles [0x00, 0x00]
    push_i16_le(wav_m, 1000);
    wav_m.push(0);
    wav_m.push(0);
    wav_m.push(0x00);
    wav_m.push(0x00);

    var dec_m, err_m = kometa_codec::wav_init(wav_m);
    assert(err_m.ok());
    assert(dec_m.header.encoding == kometa_codec::WavSampleEncoding.ImaAdpcm);
    assert(dec_m.header.info.total_frames == 14);

    var out_m: f32[14] = [0.0; 14];
    var got_m: i64     = 0;
    var off_m: i64     = 0;
    let st_m = wav_m[dec_m.header.data_offset..];
    var small: f32[5] = [0.0; 5];
    loop {
        let r = dec_m.decode_chunk(st_m[off_m..], small);
        assert(r.err.ok());
        if r.frames_written == 0 && r.bytes_consumed == 0 {
            break;
        }
        for i in 0..r.frames_written {
            out_m[got_m + i] = small[i];
        }
        got_m += r.frames_written;
        off_m += r.bytes_consumed;
    }
    assert(got_m == 14 && off_m == 14);
    assert(approx_eq_f32(out_m[0], 0.0, 1e-7));
    assert(approx_eq_f32(out_m[9], 1000.0 / 32768.0, 1e-6));

    // Seek directly into partial Block 1 at frame 10!
    let fa, off_s, serr = dec_m.seek_to_frame(10);
    assert(serr.ok() && fa == 10 && off_s == 8);
    var tail: f32[4] = [0.0; 4];
    let rs = dec_m.decode_chunk(st_m[off_s..], tail);
    assert(rs.err.ok() && rs.frames_written == 4);
    for i in 0..4 {
        assert(tail[i] == out_m[10 + i]);
    }

    // 2. Stereo IMA-ADPCM (16B block = 8B hdr + 8B words -> 9 frames) via WAVE_FORMAT_EXTENSIBLE.
    var wav_s: u8[>..] = [];
    wav_s.append("RIFF");
    push_u32_le(wav_s, 0);
    wav_s.append("WAVE");
    wav_s.append("fmt ");
    push_u32_le(wav_s, 40);
    push_u16_le(wav_s, kometa_codec::WAV_FORMAT_EXTENSIBLE);
    push_u16_le(wav_s, 2);
    push_u32_le(wav_s, 44100);
    push_u32_le(wav_s, 44100 * 16 / 9);
    push_u16_le(wav_s, 16);
    push_u16_le(wav_s, 4);
    push_u16_le(wav_s, 22);
    push_u16_le(wav_s, 9); // wSamplesPerBlock
    push_u32_le(wav_s, 3);
    wav_s.append(kometa_codec::WAV_GUID_SUBTYPE_IMA_ADPCM);
    wav_s.append("data");
    push_u32_le(wav_s, 16);
    push_i16_le(wav_s, 512);  // L pred
    wav_s.push(5);
    wav_s.push(0);
    push_i16_le(wav_s, -512); // R pred
    wav_s.push(5);
    wav_s.push(0);
    for _ in 0..8 {
        wav_s.push(0x00);
    }

    var dec_s, err_s = kometa_codec::wav_init(wav_s);
    assert(err_s.ok());
    assert(dec_s.header.encoding == kometa_codec::WavSampleEncoding.ImaAdpcm);
    assert(dec_s.header.info.total_frames == 9);
    var out_s: f32[18] = [0.0; 18];
    let res_s = dec_s.decode_chunk(wav_s[dec_s.header.data_offset..], out_s);
    assert(res_s.err.ok() && res_s.frames_written == 9 && res_s.bytes_consumed == 16);
    assert(approx_eq_f32(out_s[0], 512.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(out_s[1], -512.0 / 32768.0, 1e-6));
}

fn test_wav_g711_and_rf64() {
    // 1. G.711 mu-law (0x0007) and A-law (0x0006) WAV + seeking.
    var ulaw_wav: u8[>..] = [];
    ulaw_wav.append("RIFF");
    push_u32_le(ulaw_wav, 0);
    ulaw_wav.append("WAVE");
    ulaw_wav.append("fmt ");
    push_u32_le(ulaw_wav, 16);
    push_u16_le(ulaw_wav, kometa_codec::WAV_FORMAT_MULAW);
    push_u16_le(ulaw_wav, 2);
    push_u32_le(ulaw_wav, 8000);
    push_u32_le(ulaw_wav, 16000);
    push_u16_le(ulaw_wav, 2);
    push_u16_le(ulaw_wav, 8);
    ulaw_wav.append("fact");
    push_u32_le(ulaw_wav, 4);
    push_u32_le(ulaw_wav, 2);
    ulaw_wav.append("data");
    push_u32_le(ulaw_wav, 4);
    ulaw_wav.append("\xFF\x00\x7F\x80"); // silent(0xFF), neg max(0x00), silent(0x7F), pos max(0x80)

    var dec_u, err_u = kometa_codec::wav_init(ulaw_wav);
    assert(err_u.ok());
    assert(dec_u.header.encoding == kometa_codec::WavSampleEncoding.G711Ulaw);
    assert(dec_u.header.info.total_frames == 2);
    var out_u: f32[4] = [0.0; 4];
    let res_u = dec_u.decode_chunk(ulaw_wav[dec_u.header.data_offset..], out_u);
    assert(res_u.err.ok() && res_u.frames_written == 2 && res_u.bytes_consumed == 4);
    assert(out_u[0] == 0.0);
    assert(approx_eq_f32(out_u[1], -32124.0 / 32768.0, 1e-6));
    assert(out_u[2] == 0.0);
    assert(approx_eq_f32(out_u[3], 32124.0 / 32768.0, 1e-6));

    let sf_u, off_u, serr_u = dec_u.seek_to_frame(1);
    assert(serr_u.ok() && sf_u == 1 && off_u == 2);
    var one_u: f32[2] = [0.0; 2];
    let r1_u = dec_u.decode_chunk(ulaw_wav[dec_u.header.data_offset + off_u..], one_u);
    assert(r1_u.err.ok() && r1_u.frames_written == 1 && one_u[0] == 0.0 && one_u[1] == out_u[3]);

    // A-law (0x0006) mono
    var alaw_wav: u8[>..] = [];
    alaw_wav.append("RIFF");
    push_u32_le(alaw_wav, 0);
    alaw_wav.append("WAVE");
    alaw_wav.append("fmt ");
    push_u32_le(alaw_wav, 16);
    push_u16_le(alaw_wav, kometa_codec::WAV_FORMAT_ALAW);
    push_u16_le(alaw_wav, 1);
    push_u32_le(alaw_wav, 8000);
    push_u32_le(alaw_wav, 8000);
    alaw_wav.push(1);
    alaw_wav.push(0);
    push_u16_le(alaw_wav, 8);
    alaw_wav.append("data");
    push_u32_le(alaw_wav, 2);
    alaw_wav.append("\xD5\x55"); // A-law near-zero +/-8

    var dec_a, err_a = kometa_codec::wav_init(alaw_wav);
    assert(err_a.ok() && dec_a.header.encoding == kometa_codec::WavSampleEncoding.G711Alaw);
    var out_a: f32[2] = [0.0; 2];
    let res_a = dec_a.decode_chunk(alaw_wav[dec_a.header.data_offset..], out_a);
    assert(res_a.err.ok() && res_a.frames_written == 2);
    assert(approx_eq_f32(out_a[0], 8.0 / 32768.0, 1e-6));
    assert(approx_eq_f32(out_a[1], -8.0 / 32768.0, 1e-6));

    // 2. RF64 + ds64 (oversized JUNK via ds64 table + 0xFFFFFFFF data overridden by ds64.dataSize).
    var rf64: u8[>..] = [];
    rf64.append("RF64");
    push_u32_le(rf64, 0xFFFF_FFFF);
    rf64.append("WAVE");
    rf64.append("ds64");
    push_u32_le(rf64, 40); // 28B base + 1 * 12B table entry
    push_u64_le(rf64, 4096);
    push_u64_le(rf64, 6); // ds64.dataSize = 6 bytes (3 mono 16-bit frames)
    push_u64_le(rf64, 3); // ds64.sampleCount = 3
    push_u32_le(rf64, 1); // tableLength = 1
    rf64.append("JUNK");
    push_u64_le(rf64, 3); // odd 3-byte JUNK -> +1 pad byte
    rf64.append("JUNK");
    push_u32_le(rf64, 0xFFFF_FFFF);
    rf64.append("abc\x00");
    rf64.append("fmt ");
    push_u32_le(rf64, 16);
    push_u16_le(rf64, kometa_codec::WAV_FORMAT_PCM);
    push_u16_le(rf64, 1);
    push_u32_le(rf64, 48000);
    push_u32_le(rf64, 96000);
    push_u16_le(rf64, 2);
    push_u16_le(rf64, 16);
    rf64.append("data");
    push_u32_le(rf64, 0xFFFF_FFFF);
    push_i16_le(rf64, -16384);
    push_i16_le(rf64, 0);
    push_i16_le(rf64, 16384);

    var dec_r, err_r = kometa_codec::wav_init(rf64);
    assert(err_r.ok());
    assert(dec_r.header.is_rf64);
    assert(dec_r.header.data_size == 6);
    assert(dec_r.header.info.total_frames == 3);
    var out_r: f32[3] = [0.0; 3];
    let res_r = dec_r.decode_chunk(rf64[dec_r.header.data_offset..], out_r);
    assert(res_r.err.ok() && res_r.frames_written == 3 && res_r.bytes_consumed == 6);
    assert(out_r[0] == -0.5 && out_r[1] == 0.0 && out_r[2] == 0.5);
}

fn push_aifc_preamble(out: u8[>..]&, comp: const u8[:], channels: u16, num_frames: u32, sample_size: u16, sr: u32) {
    out.append("FORM");
    push_u32_be(out, 0);
    out.append("AIFC");
    out.append("FVER");
    push_u32_be(out, 4);
    push_u32_be(out, 0xA2805140);
    out.append("COMM");
    push_u32_be(out, 24);
    push_u16_be(out, channels);
    push_u32_be(out, num_frames);
    push_u16_be(out, sample_size);
    push_f80_rate(out, sr);
    out.append(comp);
    push_u16_be(out, 0); // empty pstring + pad
}

fn patch_aiff_form_size(buf: u8[>..]&) {
    let sz: u32 = (buf.len - 8) as! u32;
    buf[4] = ((sz >> 24) & 0xFF) as! u8;
    buf[5] = ((sz >> 16) & 0xFF) as! u8;
    buf[6] = ((sz >> 8) & 0xFF) as! u8;
    buf[7] = (sz & 0xFF) as! u8;
}

fn test_aifc_ima4_in24_in32() {
    // 1. AIFF-C `ima4` stereo (2 packets = 128 frames, 136 bytes), streamed in 50-frame chunks + seek.
    var aifc_ima: u8[>..] = [];
    push_aifc_preamble(aifc_ima, "ima4", 2, 128, 16, 44100);
    aifc_ima.append("SSND");
    push_u32_be(aifc_ima, 8 + 136);
    push_u32_be(aifc_ima, 0);
    push_u32_be(aifc_ima, 0);
    for pkt in 0..2 {
        for ch in 0..2 {
            // pred_hdr = (pkt * 512 + ch * 256) with index = 2
            let base:    i64 = (pkt * 512 + ch * 256) & 0xFF80;
            let hdr_u16: u16 = ((base as! u16) & 0xFF80) | 2;
            push_u16_be(aifc_ima, hdr_u16);
            for j in 0..32 {
                aifc_ima.push(if j == 0 { 0x10 } else { 0x00 });
            }
        }
    }
    patch_aiff_form_size(aifc_ima);

    var dec_i, err_i = kometa_codec::aiff_init(aifc_ima);
    assert(err_i.ok() && dec_i.header.is_aifc && dec_i.header.is_ima4);
    assert(dec_i.header.total_frames == 128 && dec_i.header.block_align == 68);

    var full_i: f32[256] = [0.0; 256];
    var got_i:  i64      = 0;
    var off_i:  i64      = 0;
    let st_i = aifc_ima[dec_i.header.data_offset..];
    var part: f32[100] = [0.0; 100]; // 50 stereo frames (< 64 packet size!)
    loop {
        let r = dec_i.decode_pcm(st_i[off_i..], part);
        assert(r.err.ok());
        if r.frames_written == 0 && r.bytes_consumed == 0 {
            break;
        }
        for k in 0..r.frames_written * 2 {
            full_i[got_i * 2 + k] = part[k];
        }
        got_i += r.frames_written;
        off_i += r.bytes_consumed;
    }
    assert(got_i == 128 && off_i == 136);

    // Seek to frame 80 -> aligns to packet 1 (actual=64, off=68)
    let fa_i, off_si, serr_i = dec_i.seek_to_frame(80);
    assert(serr_i.ok() && fa_i == 64 && off_si == 68);
    var p1_out: f32[128] = [0.0; 128];
    let rp1 = dec_i.decode_pcm(st_i[off_si..], p1_out);
    assert(rp1.err.ok() && rp1.frames_written == 64 && rp1.bytes_consumed == 68);

    // 2. AIFF-C `in24` and `in32`.
    var aifc_24: u8[>..] = [];
    push_aifc_preamble(aifc_24, "in24", 1, 2, 24, 48000);
    aifc_24.append("SSND");
    push_u32_be(aifc_24, 8 + 6);
    push_u32_be(aifc_24, 0);
    push_u32_be(aifc_24, 0);
    push_i24_be(aifc_24, -8388608);
    push_i24_be(aifc_24, 4194304);
    patch_aiff_form_size(aifc_24);

    var dec_24, err_24 = kometa_codec::aiff_init(aifc_24);
    assert(err_24.ok() && dec_24.header.encoding == kometa_codec::PcmSampleEncoding.PcmI24Be);
    var out_24: f32[2] = [0.0; 2];
    let res_24 = dec_24.decode_pcm(aifc_24[dec_24.header.data_offset..], out_24);
    assert(res_24.err.ok() && res_24.frames_written == 2);
    assert(out_24[0] == -1.0 && out_24[1] == 0.5);

    var aifc_32: u8[>..] = [];
    push_aifc_preamble(aifc_32, "in32", 1, 2, 32, 96000);
    aifc_32.append("SSND");
    push_u32_be(aifc_32, 8 + 8);
    push_u32_be(aifc_32, 0);
    push_u32_be(aifc_32, 0);
    push_i32_be(aifc_32, -1073741824);
    push_i32_be(aifc_32, 1073741824);
    patch_aiff_form_size(aifc_32);

    var dec_32, err_32 = kometa_codec::aiff_init(aifc_32);
    assert(err_32.ok() && dec_32.header.encoding == kometa_codec::PcmSampleEncoding.PcmI32Be);
    var out_32: f32[2] = [0.0; 2];
    let res_32 = dec_32.decode_pcm(aifc_32[dec_32.header.data_offset..], out_32);
    assert(res_32.err.ok() && res_32.frames_written == 2);
    assert(out_32[0] == -0.5 && out_32[1] == 0.5);
}

fn test_malformed_adpcm_rf64_headers() {
    // 1. RF64 missing ds64 before data -> InvalidHeader
    var rf_nods: u8[>..] = [];
    rf_nods.append("RF64");
    push_u32_le(rf_nods, 0xFFFF_FFFF);
    rf_nods.append("WAVEfmt ");
    push_u32_le(rf_nods, 16);
    push_u16_le(rf_nods, 1);
    push_u16_le(rf_nods, 1);
    push_u32_le(rf_nods, 8000);
    push_u32_le(rf_nods, 16000);
    push_u16_le(rf_nods, 2);
    push_u16_le(rf_nods, 16);
    rf_nods.append("data");
    push_u32_le(rf_nods, 4);
    let _, e1 = kometa_codec::wav_parse_header(rf_nods);
    assert(e1 == kometa_codec::CodecError.InvalidHeader);

    // 2. MS-ADPCM with bad samples_per_block (> block capacity) -> InvalidHeader
    var bad_ms: u8[>..] = [];
    build_wav_ms_adpcm_header(
        bad_ms,
        1,
        16000,
        9,
        99,
        kometa_codec::ADPCM_MS_STD_COEFF1[..],
        kometa_codec::ADPCM_MS_STD_COEFF2[..],
        0,
    );
    bad_ms.append("data");
    push_u32_le(bad_ms, 9);
    let _, e2 = kometa_codec::wav_parse_header(bad_ms);
    assert(e2 == kometa_codec::CodecError.InvalidHeader);

    // 3. MS-ADPCM corrupted predictor index (>= wNumCoef) -> CorruptedBitstream
    var bad_pred: u8[>..] = [];
    build_wav_ms_adpcm_header(
        bad_pred,
        1,
        16000,
        9,
        6,
        kometa_codec::ADPCM_MS_STD_COEFF1[..],
        kometa_codec::ADPCM_MS_STD_COEFF2[..],
        0,
    );
    bad_pred.append("data");
    push_u32_le(bad_pred, 9);
    bad_pred.push(9); // invalid predictor >= 7
    for _ in 0..8 {
        bad_pred.push(0);
    }
    var dec_bp, err_bp = kometa_codec::wav_init(bad_pred);
    assert(err_bp.ok());
    var out_bp: f32[6] = [0.0; 6];
    let res_bp = dec_bp.decode_chunk(bad_pred[dec_bp.header.data_offset..], out_bp);
    assert(res_bp.err == kometa_codec::CodecError.CorruptedBitstream);

    // 4. IMA-ADPCM with block_align < 4*ch -> InvalidHeader
    var bad_ima: u8[>..] = [];
    build_wav_ima_adpcm_header(bad_ima, 2, 16000, 6, 4, 0);
    bad_ima.append("data");
    push_u32_le(bad_ima, 6);
    let _, e4 = kometa_codec::wav_parse_header(bad_ima);
    assert(e4 == kometa_codec::CodecError.InvalidHeader);

    // 5. AIFF-C ima4 with invalid bit depth 8 -> UnsupportedBitDepth
    var bad_aifc: u8[>..] = [];
    push_aifc_preamble(bad_aifc, "ima4", 1, 64, 8, 44100);
    bad_aifc.append("SSND");
    push_u32_be(bad_aifc, 8);
    push_u32_be(bad_aifc, 0);
    push_u32_be(bad_aifc, 0);
    patch_aiff_form_size(bad_aifc);
    let _, e5 = kometa_codec::aiff_parse_header(bad_aifc);
    assert(e5 == kometa_codec::CodecError.UnsupportedBitDepth);
}

fn main() {
    test_wav_ms_adpcm_mono_and_stereo();
    test_wav_ima_adpcm_mono_and_stereo();
    test_wav_g711_and_rf64();
    test_aifc_ima4_in24_in32();
    test_malformed_adpcm_rf64_headers();
    print("codec adpcm tests ok\n");
}
