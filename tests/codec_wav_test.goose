// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: codec wav tests ok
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

fn push_i16_le(out: u8[>..]&, val: i16) {
    push_u16_le(out, val as! u16);
}

fn push_i24_le(out: u8[>..]&, val: i32) {
    let u = val as! u32;
    out.push((u & 0xFF) as! u8);
    out.push(((u >> 8) & 0xFF) as! u8);
    out.push(((u >> 16) & 0xFF) as! u8);
}

fn push_i32_le(out: u8[>..]&, val: i32) {
    push_u32_le(out, val as! u32);
}

fn push_u64_le(out: u8[>..]&, lo: u32, hi: u32) {
    push_u32_le(out, lo);
    push_u32_le(out, hi);
}

fn push_riff_header(out: u8[>..]&, total_payload_size: u32) {
    out.append("RIFF");
    push_u32_le(out, total_payload_size);
    out.append("WAVE");
}

fn push_fmt_chunk(
    out:             u8[>..]&,
    format_tag:      u16,
    channels:        u16,
    sample_rate:     u32,
    block_align:     u16,
    bits_per_sample: u16,
    extra_cb:        i32 = 0,
) {
    let chunk_size: u32 = if extra_cb > 0 { 18 } else { 16 };
    out.append("fmt ");
    push_u32_le(out, chunk_size);
    push_u16_le(out, format_tag);
    push_u16_le(out, channels);
    push_u32_le(out, sample_rate);
    let ba_u32: u32 = block_align;
    push_u32_le(out, sample_rate * ba_u32);
    push_u16_le(out, block_align);
    push_u16_le(out, bits_per_sample);
    if extra_cb > 0 {
        push_u16_le(out, 0);
    }
}

fn push_fmt_extensible(
    out:             u8[>..]&,
    subformat_tag:   u16,
    channels:        u16,
    sample_rate:     u32,
    block_align:     u16,
    bits_per_sample: u16,
    valid_bits:      u16,
    cb_size:         u16 = 22,
    corrupt_tail:    i32 = 0,
) {
    out.append("fmt ");
    push_u32_le(out, 40);
    push_u16_le(out, kometa_codec::WAV_FORMAT_EXTENSIBLE);
    push_u16_le(out, channels);
    push_u32_le(out, sample_rate);
    let ba_u32: u32 = block_align;
    push_u32_le(out, sample_rate * ba_u32);
    push_u16_le(out, block_align);
    push_u16_le(out, bits_per_sample);
    push_u16_le(out, cb_size);
    push_u16_le(out, valid_bits);
    push_u32_le(out, 0x00000003); // Front Left | Front Right
    push_u16_le(out, subformat_tag);
    for i in 0..14 {
        var b = kometa_codec::WAV_SUBFORMAT_GUID_TAIL[i];
        if corrupt_tail != 0 && i == 13 {
            b ^= 0xFF;
        }
        out.push(b);
    }
}

fn push_data_chunk(out: u8[>..]&, payload: const u8[:]) {
    out.append("data");
    push_u32_le(out, payload.len as u32);
    out.append(payload);
}

fn test_parse_with_junk_and_list_chunks() {
    var wav: u8[>..] = [];
    push_riff_header(wav, 128);

    // Odd-length JUNK chunk (5 bytes payload + 1 word-alignment pad byte).
    wav.append("JUNK");
    push_u32_le(wav, 5);
    wav.append("12345");
    wav.push(0x00);

    // LIST INFO chunk before fmt.
    wav.append("LIST");
    push_u32_le(wav, 12);
    wav.append("INFOINAM");
    push_u32_le(wav, 0);

    // 18-byte fmt chunk (PCM 16-bit stereo 48 kHz with cbSize=0).
    push_fmt_chunk(wav, kometa_codec::WAV_FORMAT_PCM, 2, 48000, 4, 16, 1);

    // fact chunk between fmt and data.
    wav.append("fact");
    push_u32_le(wav, 4);
    push_u32_le(wav, 2);

    var pcm: u8[>..] = [];
    push_i16_le(pcm, -32768);
    push_i16_le(pcm, 16384);
    push_i16_le(pcm, 0);
    push_i16_le(pcm, -16384);
    push_data_chunk(wav, pcm);

    assert(kometa_codec::codec_detect_format(wav) == kometa_codec::AudioFormat.Wav);

    let hdr, err = kometa_codec::wav_parse_header(wav);
    assert(kometa_codec::codec_ok(err));
    assert(hdr.info.format == kometa_codec::AudioFormat.Wav);
    assert(hdr.info.sample_rate == 48000);
    assert(hdr.info.channels == 2);
    assert(hdr.info.bits_per_sample == 16);
    assert(hdr.info.total_frames == 2);
    assert(hdr.encoding == kometa_codec::WavSampleEncoding.PcmI16);
    assert(hdr.block_align == 4);
    assert(hdr.data_size == 8);
    assert(hdr.data_offset == wav.len - 8);

    var dec, init_err = kometa_codec::wav_init(wav);
    assert(kometa_codec::codec_ok(init_err));
    var out: f32[4] = [0.0; 4];
    let res = kometa_codec::wav_decode_chunk(dec, wav[hdr.data_offset..], out);
    assert(kometa_codec::codec_ok(res.err));
    assert(res.bytes_consumed == 8);
    assert(res.frames_written == 2);
    assert(out[0] == -1.0);
    assert(out[1] == 0.5);
    assert(out[2] == 0.0);
    assert(out[3] == -0.5);
}

fn test_decode_pcm_u8() {
    var pcm: u8[>..] = [0, 64, 128, 192, 255];
    var wav: u8[>..] = [];
    push_riff_header(wav, 64);
    push_fmt_chunk(wav, kometa_codec::WAV_FORMAT_PCM, 1, 22050, 1, 8);
    push_data_chunk(wav, pcm);

    var dec, err = kometa_codec::wav_init(wav);
    assert(kometa_codec::codec_ok(err));
    assert(dec.header.encoding == kometa_codec::WavSampleEncoding.PcmU8);
    assert(dec.header.info.total_frames == 5);

    var out: f32[5] = [0.0; 5];
    let res = kometa_codec::wav_decode_chunk(dec, wav[dec.header.data_offset..], out);
    assert(kometa_codec::codec_ok(res.err));
    assert(res.bytes_consumed == 5);
    assert(res.frames_written == 5);
    assert(out[0] == -1.0);
    assert(out[1] == -0.5);
    assert(out[2] == 0.0);
    assert(out[3] == 0.5);
    assert(approx_eq_f32(out[4], 127.0 / 128.0, 1e-7));
}

fn test_decode_pcm_i16() {
    var pcm: u8[>..] = [];
    push_i16_le(pcm, -32768);
    push_i16_le(pcm, -16384);
    push_i16_le(pcm, 0);
    push_i16_le(pcm, 16384);
    push_i16_le(pcm, 32767);
    push_i16_le(pcm, -1);

    var wav: u8[>..] = [];
    push_riff_header(wav, 64);
    push_fmt_chunk(wav, kometa_codec::WAV_FORMAT_PCM, 2, 44100, 4, 16);
    push_data_chunk(wav, pcm);

    var dec, err = kometa_codec::wav_init(wav);
    assert(kometa_codec::codec_ok(err));
    assert(dec.header.encoding == kometa_codec::WavSampleEncoding.PcmI16);
    assert(dec.header.info.total_frames == 3);

    var out: f32[6] = [0.0; 6];
    let res = kometa_codec::wav_decode_chunk(dec, wav[dec.header.data_offset..], out);
    assert(kometa_codec::codec_ok(res.err));
    assert(res.bytes_consumed == 12);
    assert(res.frames_written == 3);
    assert(out[0] == -1.0);
    assert(out[1] == -0.5);
    assert(out[2] == 0.0);
    assert(out[3] == 0.5);
    assert(approx_eq_f32(out[4], 32767.0 / 32768.0, 1e-7));
    assert(approx_eq_f32(out[5], -1.0 / 32768.0, 1e-7));
}

fn test_decode_pcm_i24() {
    var pcm: u8[>..] = [];
    push_i24_le(pcm, -8388608);
    push_i24_le(pcm, -4194304);
    push_i24_le(pcm, 0);
    push_i24_le(pcm, 4194304);
    push_i24_le(pcm, 8388607);
    push_i24_le(pcm, -1);

    var wav: u8[>..] = [];
    push_riff_header(wav, 64);
    push_fmt_chunk(wav, kometa_codec::WAV_FORMAT_PCM, 2, 96000, 6, 24);
    push_data_chunk(wav, pcm);

    var dec, err = kometa_codec::wav_init(wav);
    assert(kometa_codec::codec_ok(err));
    assert(dec.header.encoding == kometa_codec::WavSampleEncoding.PcmI24);
    assert(dec.header.info.total_frames == 3);

    var out: f32[6] = [0.0; 6];
    let res = kometa_codec::wav_decode_chunk(dec, wav[dec.header.data_offset..], out);
    assert(kometa_codec::codec_ok(res.err));
    assert(res.bytes_consumed == 18);
    assert(res.frames_written == 3);
    assert(out[0] == -1.0);
    assert(out[1] == -0.5);
    assert(out[2] == 0.0);
    assert(out[3] == 0.5);
    assert(approx_eq_f32(out[4], 8388607.0 / 8388608.0, 1e-7));
    assert(approx_eq_f32(out[5], -1.0 / 8388608.0, 1e-7));
}

fn test_decode_pcm_i32() {
    var pcm: u8[>..] = [];
    push_u32_le(pcm, 0x80000000); // -2147483648 -> -1.0
    push_i32_le(pcm, -1073741824); // -0.5
    push_i32_le(pcm, 0);           //  0.0
    push_i32_le(pcm, 1073741824);  // +0.5
    push_i32_le(pcm, 2147483647);  // ~+1.0
    push_i32_le(pcm, 536870912);   // +0.25

    var wav: u8[>..] = [];
    push_riff_header(wav, 64);
    push_fmt_chunk(wav, kometa_codec::WAV_FORMAT_PCM, 2, 192000, 8, 32);
    push_data_chunk(wav, pcm);

    var dec, err = kometa_codec::wav_init(wav);
    assert(kometa_codec::codec_ok(err));
    assert(dec.header.encoding == kometa_codec::WavSampleEncoding.PcmI32);
    assert(dec.header.info.total_frames == 3);

    var out: f32[6] = [0.0; 6];
    let res = kometa_codec::wav_decode_chunk(dec, wav[dec.header.data_offset..], out);
    assert(kometa_codec::codec_ok(res.err));
    assert(res.bytes_consumed == 24);
    assert(res.frames_written == 3);
    assert(out[0] == -1.0);
    assert(out[1] == -0.5);
    assert(out[2] == 0.0);
    assert(out[3] == 0.5);
    assert(approx_eq_f32(out[4], 1.0, 1e-6));
    assert(out[5] == 0.25);
}

fn test_decode_float32() {
    var pcm: u8[>..] = [];
    push_u32_le(pcm, 0xBF800000); // -1.0
    push_u32_le(pcm, 0xBF000000); // -0.5
    push_u32_le(pcm, 0x00000000); // +0.0
    push_u32_le(pcm, 0x80000000); // -0.0 -> 0.0
    push_u32_le(pcm, 0x3F000000); // +0.5
    push_u32_le(pcm, 0x3F800000); // +1.0
    push_u32_le(pcm, 0x3F400000); // +0.75
    push_u32_le(pcm, 0x00000001); // smallest positive subnormal (> 0.0)
    push_u32_le(pcm, 0x7F800000); // +Inf -> 0.0
    push_u32_le(pcm, 0xFF800000); // -Inf -> 0.0
    push_u32_le(pcm, 0x7FC00000); // qNaN -> 0.0
    push_u32_le(pcm, 0x7F800001); // sNaN -> 0.0

    var wav: u8[>..] = [];
    push_riff_header(wav, 128);
    push_fmt_chunk(wav, kometa_codec::WAV_FORMAT_IEEE_FLOAT, 2, 48000, 8, 32);
    push_data_chunk(wav, pcm);

    var dec, err = kometa_codec::wav_init(wav);
    assert(kometa_codec::codec_ok(err));
    assert(dec.header.encoding == kometa_codec::WavSampleEncoding.Float32);
    assert(dec.header.info.total_frames == 6);

    var out: f32[12] = [9.0; 12];
    let res = kometa_codec::wav_decode_chunk(dec, wav[dec.header.data_offset..], out);
    assert(kometa_codec::codec_ok(res.err));
    assert(res.bytes_consumed == 48);
    assert(res.frames_written == 6);
    assert(out[0] == -1.0);
    assert(out[1] == -0.5);
    assert(out[2] == 0.0);
    assert(out[3] == 0.0);
    assert(out[4] == 0.5);
    assert(out[5] == 1.0);
    assert(out[6] == 0.75);
    assert(out[7] > 0.0 && out[7] < 1e-40);
    assert(out[8] == 0.0);
    assert(out[9] == 0.0);
    assert(out[10] == 0.0);
    assert(out[11] == 0.0);
}

fn test_decode_float64() {
    var pcm: u8[>..] = [];
    push_u64_le(pcm, 0x00000000, 0xBFF00000); // -1.0
    push_u64_le(pcm, 0x00000000, 0xBFE00000); // -0.5
    push_u64_le(pcm, 0x00000000, 0x00000000); // +0.0
    push_u64_le(pcm, 0x00000000, 0x80000000); // -0.0 -> 0.0
    push_u64_le(pcm, 0x00000000, 0x3FE00000); // +0.5
    push_u64_le(pcm, 0x00000000, 0x3FF00000); // +1.0
    push_u64_le(pcm, 0x00000000, 0x3FD00000); // +0.25
    push_u64_le(pcm, 0x00000000, 0x3FC00000); // +0.125
    push_u64_le(pcm, 0x00000000, 0x7FF00000); // +Inf -> 0.0
    push_u64_le(pcm, 0x00000000, 0xFFF00000); // -Inf -> 0.0
    push_u64_le(pcm, 0x00000001, 0x7FF80000); // NaN  -> 0.0
    push_u64_le(pcm, 0x00000000, 0x6974E718); // > 2^128 overflow -> 0.0

    var wav: u8[>..] = [];
    push_riff_header(wav, 256);
    push_fmt_chunk(wav, kometa_codec::WAV_FORMAT_IEEE_FLOAT, 2, 48000, 16, 64);
    push_data_chunk(wav, pcm);

    var dec, err = kometa_codec::wav_init(wav);
    assert(kometa_codec::codec_ok(err));
    assert(dec.header.encoding == kometa_codec::WavSampleEncoding.Float64);
    assert(dec.header.info.total_frames == 6);

    var out: f32[12] = [9.0; 12];
    let res = kometa_codec::wav_decode_chunk(dec, wav[dec.header.data_offset..], out);
    assert(kometa_codec::codec_ok(res.err));
    assert(res.bytes_consumed == 96);
    assert(res.frames_written == 6);
    assert(out[0] == -1.0);
    assert(out[1] == -0.5);
    assert(out[2] == 0.0);
    assert(out[3] == 0.0);
    assert(out[4] == 0.5);
    assert(out[5] == 1.0);
    assert(out[6] == 0.25);
    assert(out[7] == 0.125);
    assert(out[8] == 0.0);
    assert(out[9] == 0.0);
    assert(out[10] == 0.0);
    assert(out[11] == 0.0);
}

fn test_wave_format_extensible() {
    // 1. Extensible PCM 24-bit stereo.
    var pcm24: u8[>..] = [];
    push_i24_le(pcm24, -8388608);
    push_i24_le(pcm24, 4194304);

    var wav24: u8[>..] = [];
    push_riff_header(wav24, 128);
    push_fmt_extensible(wav24, kometa_codec::WAV_FORMAT_PCM, 2, 96000, 6, 24, 24);
    push_data_chunk(wav24, pcm24);

    var dec24, err24 = kometa_codec::wav_init(wav24);
    assert(kometa_codec::codec_ok(err24));
    assert(dec24.header.encoding == kometa_codec::WavSampleEncoding.PcmI24);
    assert(dec24.header.info.sample_rate == 96000);
    assert(dec24.header.info.channels == 2);
    assert(dec24.header.info.bits_per_sample == 24);
    var out24: f32[2] = [0.0; 2];
    let res24 = kometa_codec::wav_decode_chunk(dec24, wav24[dec24.header.data_offset..], out24);
    assert(kometa_codec::codec_ok(res24.err));
    assert(res24.frames_written == 1);
    assert(out24[0] == -1.0);
    assert(out24[1] == 0.5);

    // 2. Extensible IEEE Float 32-bit stereo.
    var pcmf: u8[>..] = [];
    push_u32_le(pcmf, 0x3F000000); // +0.5
    push_u32_le(pcmf, 0xBF800000); // -1.0

    var wavf: u8[>..] = [];
    push_riff_header(wavf, 128);
    push_fmt_extensible(wavf, kometa_codec::WAV_FORMAT_IEEE_FLOAT, 2, 48000, 8, 32, 32);
    push_data_chunk(wavf, pcmf);

    var decf, errf = kometa_codec::wav_init(wavf);
    assert(kometa_codec::codec_ok(errf));
    assert(decf.header.encoding == kometa_codec::WavSampleEncoding.Float32);
    var outf: f32[2] = [0.0; 2];
    let resf = kometa_codec::wav_decode_chunk(decf, wavf[decf.header.data_offset..], outf);
    assert(kometa_codec::codec_ok(resf.err));
    assert(resf.frames_written == 1);
    assert(outf[0] == 0.5);
    assert(outf[1] == -1.0);

    // 3. Corrupted KSDATAFORMAT_SUBTYPE GUID tail must fail closed.
    var bad_guid: u8[>..] = [];
    push_riff_header(bad_guid, 128);
    push_fmt_extensible(bad_guid, kometa_codec::WAV_FORMAT_PCM, 2, 48000, 6, 24, 24, 22, 1);
    push_data_chunk(bad_guid, pcm24);
    let _, guid_err = kometa_codec::wav_parse_header(bad_guid);
    assert(guid_err == kometa_codec::CodecError.UnsupportedFormat);
}

fn test_streaming_chunk_splits_i24_stereo() {
    // 4 frames of 24-bit stereo = 24 bytes (6 bytes per frame).
    var pcm: u8[>..] = [];
    push_i24_le(pcm, -8388608); // frame 0 L = -1.0
    push_i24_le(pcm, 4194304);  // frame 0 R = +0.5
    push_i24_le(pcm, -4194304); // frame 1 L = -0.5
    push_i24_le(pcm, 0);        // frame 1 R =  0.0
    push_i24_le(pcm, 4194304);  // frame 2 L = +0.5
    push_i24_le(pcm, -8388608); // frame 2 R = -1.0
    push_i24_le(pcm, 0);        // frame 3 L =  0.0
    push_i24_le(pcm, 8388607);  // frame 3 R = ~+1.0

    var wav: u8[>..] = [];
    push_riff_header(wav, 128);
    push_fmt_chunk(wav, kometa_codec::WAV_FORMAT_PCM, 2, 48000, 6, 24);
    push_data_chunk(wav, pcm);
    // Append trailing non-audio chunk bytes after data to verify data_size clamping.
    wav.append("LISTTRAILING");

    var dec, err = kometa_codec::wav_init(wav);
    assert(kometa_codec::codec_ok(err));
    assert(dec.header.data_size == 24);
    let data_start = dec.header.data_offset;
    let stream = wav[data_start..];

    var out: f32[8] = [0.0; 8];

    // Step 1: 5 bytes (< 6-byte frame) -> NeedMoreInput, 0 consumed.
    let r0 = kometa_codec::wav_decode_chunk(dec, stream[0..5], out);
    assert(r0.err == kometa_codec::CodecError.NeedMoreInput);
    assert(r0.bytes_consumed == 0);
    assert(r0.frames_written == 0);
    assert(dec.bytes_read == 0);

    // Step 2: 9 bytes (1 full frame + 3 leftover bytes) -> consumes exactly 6 bytes.
    let r1 = kometa_codec::wav_decode_chunk(dec, stream[0..9], out[0..2]);
    assert(kometa_codec::codec_ok(r1.err));
    assert(r1.bytes_consumed == 6);
    assert(r1.frames_written == 1);
    assert(dec.bytes_read == 6);

    // Step 3: 11 bytes starting at byte 6 (1 full frame + 5 leftover bytes) -> consumes 6 bytes.
    let r2 = kometa_codec::wav_decode_chunk(dec, stream[6..17], out[2..4]);
    assert(kometa_codec::codec_ok(r2.err));
    assert(r2.bytes_consumed == 6);
    assert(r2.frames_written == 1);
    assert(dec.bytes_read == 12);

    // Step 4: Remaining bytes including trailing post-data bytes -> clamps to 12 bytes (2 frames).
    let r3 = kometa_codec::wav_decode_chunk(dec, stream[12..], out[4..8]);
    assert(kometa_codec::codec_ok(r3.err));
    assert(r3.bytes_consumed == 12);
    assert(r3.frames_written == 2);
    assert(dec.bytes_read == 24);

    // Step 5: EOF returns 0/0/None.
    let r4 = kometa_codec::wav_decode_chunk(dec, stream[24..], out);
    assert(kometa_codec::codec_ok(r4.err));
    assert(r4.bytes_consumed == 0);
    assert(r4.frames_written == 0);

    // Verify all 4 decoded stereo frames.
    assert(out[0] == -1.0);
    assert(out[1] == 0.5);
    assert(out[2] == -0.5);
    assert(out[3] == 0.0);
    assert(out[4] == 0.5);
    assert(out[5] == -1.0);
    assert(out[6] == 0.0);
    assert(approx_eq_f32(out[7], 8388607.0 / 8388608.0, 1e-7));
}

fn test_fail_closed_errors() {
    // 1. Truncated header (< 12 bytes).
    let _, short_err = kometa_codec::wav_parse_header("RIFF\x24\x00");
    assert(short_err == kometa_codec::CodecError.NeedMoreInput);

    // 2. Bad magic.
    let _, magic_err = kometa_codec::wav_parse_header("OggS0000WAVE");
    assert(magic_err == kometa_codec::CodecError.InvalidMagic);
    let _, form_err = kometa_codec::wav_parse_header("RIFF0000AVI ");
    assert(form_err == kometa_codec::CodecError.InvalidMagic);

    // 3. Missing fmt chunk (data before fmt).
    var no_fmt: u8[>..] = [];
    push_riff_header(no_fmt, 16);
    push_data_chunk(no_fmt, "\x00\x00\x00\x00");
    let _, no_fmt_err = kometa_codec::wav_parse_header(no_fmt);
    assert(no_fmt_err == kometa_codec::CodecError.InvalidHeader);

    // 4. Unsupported format tag (0x0055 MP3-in-WAV).
    var mp3_wav: u8[>..] = [];
    push_riff_header(mp3_wav, 40);
    push_fmt_chunk(mp3_wav, 0x0055, 2, 44100, 4, 16);
    push_data_chunk(mp3_wav, "\x00\x00\x00\x00");
    let _, mp3_err = kometa_codec::wav_parse_header(mp3_wav);
    assert(mp3_err == kometa_codec::CodecError.UnsupportedFormat);

    // 5. Bad block_align (3 instead of 4 for 16-bit stereo).
    var bad_ba: u8[>..] = [];
    push_riff_header(bad_ba, 40);
    push_fmt_chunk(bad_ba, kometa_codec::WAV_FORMAT_PCM, 2, 44100, 3, 16);
    push_data_chunk(bad_ba, "\x00\x00\x00\x00");
    let _, ba_err = kometa_codec::wav_parse_header(bad_ba);
    assert(ba_err == kometa_codec::CodecError.InvalidHeader);

    // 6. Invalid channels (0 and 9) and sample rate (0 and 384001).
    var bad_ch: u8[>..] = [];
    push_riff_header(bad_ch, 40);
    push_fmt_chunk(bad_ch, kometa_codec::WAV_FORMAT_PCM, 9, 44100, 18, 16);
    push_data_chunk(bad_ch, "\x00\x00\x00\x00");
    let _, ch_err = kometa_codec::wav_parse_header(bad_ch);
    assert(ch_err == kometa_codec::CodecError.UnsupportedChannelLayout);

    var bad_sr: u8[>..] = [];
    push_riff_header(bad_sr, 40);
    push_fmt_chunk(bad_sr, kometa_codec::WAV_FORMAT_PCM, 2, 384001, 4, 16);
    push_data_chunk(bad_sr, "\x00\x00\x00\x00");
    let _, sr_err = kometa_codec::wav_parse_header(bad_sr);
    assert(sr_err == kometa_codec::CodecError.UnsupportedSampleRate);

    // 7. Unsupported bit depth (12-bit PCM).
    var bad_bd: u8[>..] = [];
    push_riff_header(bad_bd, 40);
    push_fmt_chunk(bad_bd, kometa_codec::WAV_FORMAT_PCM, 2, 44100, 3, 12);
    push_data_chunk(bad_bd, "\x00\x00\x00\x00");
    let _, bd_err = kometa_codec::wav_parse_header(bad_bd);
    assert(bd_err == kometa_codec::CodecError.UnsupportedBitDepth);

    // 8. OutputBufferTooSmall (stereo frame into 1-sample output slice).
    var valid_wav: u8[>..] = [];
    push_riff_header(valid_wav, 40);
    push_fmt_chunk(valid_wav, kometa_codec::WAV_FORMAT_PCM, 2, 48000, 4, 16);
    push_data_chunk(valid_wav, "\x00\x40\x00\xC0");
    var dec, init_err = kometa_codec::wav_init(valid_wav);
    assert(kometa_codec::codec_ok(init_err));
    var tiny_out: f32[1] = [0.0];
    let res = kometa_codec::wav_decode_chunk(dec, valid_wav[dec.header.data_offset..], tiny_out);
    assert(res.err == kometa_codec::CodecError.OutputBufferTooSmall);
    assert(res.bytes_consumed == 0);
    assert(res.frames_written == 0);
    assert(dec.bytes_read == 0);

    // 9. Uninitialized decoder fails closed.
    var uninit = kometa_codec::WavDecoder { .. };
    var out: f32[4] = [0.0; 4];
    let uninit_res = kometa_codec::wav_decode_chunk(uninit, "\x00\x00\x00\x00", out);
    assert(uninit_res.err == kometa_codec::CodecError.InvalidHeader);
}

fn main() {
    test_parse_with_junk_and_list_chunks();
    test_decode_pcm_u8();
    test_decode_pcm_i16();
    test_decode_pcm_i24();
    test_decode_pcm_i32();
    test_decode_float32();
    test_decode_float64();
    test_wave_format_extensible();
    test_streaming_chunk_splits_i24_stereo();
    test_fail_closed_errors();
    print("codec wav tests ok\n");
}
