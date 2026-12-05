// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: codec wav tests ok
import std;
import kometa_codec from "..";

fn push_u16_le<B>(out: B&, v: u16) {
    out.push((v & 0xFF) as u8);
    out.push(((v >> 8) & 0xFF) as u8);
}

fn push_u32_le<B>(out: B&, v: u32) {
    out.push((v & 0xFF) as u8);
    out.push(((v >> 8) & 0xFF) as u8);
    out.push(((v >> 16) & 0xFF) as u8);
    out.push(((v >> 24) & 0xFF) as u8);
}

fn push_i24_le<B>(out: B&, v: i32) {
    let u = v as! u32;
    out.push((u & 0xFF) as u8);
    out.push(((u >> 8) & 0xFF) as u8);
    out.push(((u >> 16) & 0xFF) as u8);
}

fn approx_eq(a: f32, b: f32, eps: f32) -> bool {
    return abs(a - b) <= eps;
}

fn build_simple_wav<B>(
    out:         B&,
    format_tag:  u16,
    channels:    u16,
    sample_rate: u32,
    bits:        u16,
    pcm_payload: const u8[:],
    add_junk:    bool,
) {
    out.clear();
    out.append("RIFF");
    push_u32_le(out, 0); // patched below
    out.append("WAVE");

    if add_junk {
        // Odd-sized JUNK chunk (5 bytes + 1 word-alignment pad byte) + LIST chunk.
        out.append("JUNK");
        push_u32_le(out, 5);
        out.append("abcde");
        out.push(0);

        out.append("LIST");
        push_u32_le(out, 4);
        out.append("INFO");
    }

    let block_align: u16 = channels * (bits >> 3);
    let byte_rate:   u32 = sample_rate * (block_align as u32);
    out.append("fmt ");
    push_u32_le(out, 16);
    push_u16_le(out, format_tag);
    push_u16_le(out, channels);
    push_u32_le(out, sample_rate);
    push_u32_le(out, byte_rate);
    push_u16_le(out, block_align);
    push_u16_le(out, bits);

    out.append("data");
    push_u32_le(out, pcm_payload.len as! u32);
    out.append(pcm_payload);

    let riff_size = (out.len - 8) as! u32;
    out[4] = (riff_size & 0xFF) as u8;
    out[5] = ((riff_size >> 8) & 0xFF) as u8;
    out[6] = ((riff_size >> 16) & 0xFF) as u8;
    out[7] = ((riff_size >> 24) & 0xFF) as u8;
}

fn test_header_skip_junk_and_u8_i16() {
    var pcm_u8: u8[..16] = [];
    pcm_u8.push(0);   // -1.0
    pcm_u8.push(128); //  0.0
    pcm_u8.push(192); // +0.5
    pcm_u8.push(64);  // -0.5

    var wav: u8[..256] = [];
    build_simple_wav(wav, kometa_codec::WAV_FORMAT_PCM, 2, 44100, 8, pcm_u8[..], true);

    var dec, err = kometa_codec::wav_init(wav[..]);
    assert(kometa_codec::codec_ok(err));
    assert(dec.header.info.sample_rate == 44100);
    assert(dec.header.info.channels == 2);
    assert(dec.header.info.bits_per_sample == 8);
    assert(dec.header.info.total_frames == 2);
    assert(dec.header.encoding == kometa_codec::WavSampleEncoding.PcmU8);

    var out: f32[4] = [0.0; 4];
    let res = kometa_codec::wav_decode_chunk(dec, wav[dec.header.data_offset..], out[..]);
    assert(kometa_codec::codec_ok(res.err));
    assert(res.frames_written == 2);
    assert(res.bytes_consumed == 4);
    assert(approx_eq(out[0], -1.0, 1e-6));
    assert(approx_eq(out[1], 0.0, 1e-6));
    assert(approx_eq(out[2], 0.5, 1e-6));
    assert(approx_eq(out[3], -0.5, 1e-6));

    // Signed 16-bit mono
    var pcm_i16: u8[..16] = [];
    push_u16_le(pcm_i16, 0x8000); // -32768 -> -1.0
    push_u16_le(pcm_i16, 0x0000); // 0 -> 0.0
    push_u16_le(pcm_i16, 0x4000); // +16384 -> +0.5
    push_u16_le(pcm_i16, 0x7FFF); // +32767 -> ~+1.0

    build_simple_wav(wav, kometa_codec::WAV_FORMAT_PCM, 1, 48000, 16, pcm_i16[..], false);
    var dec16, err16 = kometa_codec::wav_init(wav[..]);
    assert(kometa_codec::codec_ok(err16));
    assert(dec16.header.encoding == kometa_codec::WavSampleEncoding.PcmI16);

    let res16 = kometa_codec::wav_decode_chunk(dec16, wav[dec16.header.data_offset..], out[..]);
    assert(kometa_codec::codec_ok(res16.err));
    assert(res16.frames_written == 4);
    assert(approx_eq(out[0], -1.0, 1e-6));
    assert(approx_eq(out[1], 0.0, 1e-6));
    assert(approx_eq(out[2], 0.5, 1e-6));
    assert(approx_eq(out[3], 32767.0 / 32768.0, 1e-5));
}

fn test_i24_i32_and_chunk_splits() {
    // 24-bit stereo: 6 bytes per frame, 3 frames = 18 bytes.
    var pcm24: u8[..32] = [];
    push_i24_le(pcm24, -8388608); // -1.0
    push_i24_le(pcm24, 4194304);  // +0.5
    push_i24_le(pcm24, -4194304); // -0.5
    push_i24_le(pcm24, 0);        //  0.0
    push_i24_le(pcm24, 8388607);  // ~+1.0
    push_i24_le(pcm24, -1);       // ~0.0

    var wav: u8[..256] = [];
    build_simple_wav(wav, kometa_codec::WAV_FORMAT_PCM, 2, 48000, 24, pcm24[..], false);
    var dec24, err24 = kometa_codec::wav_init(wav[..]);
    assert(kometa_codec::codec_ok(err24));
    assert(dec24.header.block_align == 6);
    assert(dec24.header.info.total_frames == 3);

    let data = wav[dec24.header.data_offset..];
    var out: f32[6] = [0.0; 6];

    // Feed 5 bytes (< 1 frame of 6 bytes) -> NeedMoreInput, 0 consumed.
    let r_short = kometa_codec::wav_decode_chunk(dec24, data[..5], out[..]);
    assert(r_short.err == kometa_codec::CodecError.NeedMoreInput);
    assert(r_short.bytes_consumed == 0);

    // Feed 10 bytes -> decodes exactly 1 frame (6 bytes), leaves 4 unconsumed.
    let r1 = kometa_codec::wav_decode_chunk(dec24, data[..10], out[..]);
    assert(kometa_codec::codec_ok(r1.err));
    assert(r1.frames_written == 1);
    assert(r1.bytes_consumed == 6);
    assert(approx_eq(out[0], -1.0, 1e-6));
    assert(approx_eq(out[1], 0.5, 1e-6));

    // Feed remaining 12 bytes -> decodes 2 frames.
    let r2 = kometa_codec::wav_decode_chunk(dec24, data[6..], out[2..]);
    assert(kometa_codec::codec_ok(r2.err));
    assert(r2.frames_written == 2);
    assert(r2.bytes_consumed == 12);
    assert(approx_eq(out[2], -0.5, 1e-6));
    assert(approx_eq(out[3], 0.0, 1e-6));
    assert(approx_eq(out[4], 1.0, 1e-5));

    // EOF returns 0 frames, CodecError.None.
    let r_eof = kometa_codec::wav_decode_chunk(dec24, data[..], out[..]);
    assert(kometa_codec::codec_ok(r_eof.err));
    assert(r_eof.frames_written == 0);

    // 32-bit signed integer PCM
    var pcm32: u8[..16] = [];
    push_u32_le(pcm32, 0x80000000); // -1.0
    push_u32_le(pcm32, 0x40000000); // +0.5
    build_simple_wav(wav, kometa_codec::WAV_FORMAT_PCM, 1, 96000, 32, pcm32[..], false);
    var dec32, err32 = kometa_codec::wav_init(wav[..]);
    assert(kometa_codec::codec_ok(err32));
    var out2: f32[2] = [0.0; 2];
    let r32 = kometa_codec::wav_decode_chunk(dec32, wav[dec32.header.data_offset..], out2[..]);
    assert(kometa_codec::codec_ok(r32.err));
    assert(r32.frames_written == 2);
    assert(approx_eq(out2[0], -1.0, 1e-6));
    assert(approx_eq(out2[1], 0.5, 1e-6));
}

fn test_ieee_float32_and_float64_and_extensible() {
    // IEEE Float32: -1.0 (0xBF800000), +0.5 (0x3F000000), NaN (0x7FC00000), +Inf (0x7F800000)
    var f32_bytes: u8[..16] = [];
    push_u32_le(f32_bytes, 0xBF800000);
    push_u32_le(f32_bytes, 0x3F000000);
    push_u32_le(f32_bytes, 0x7FC00000);
    push_u32_le(f32_bytes, 0x7F800000);

    var wav: u8[..256] = [];
    build_simple_wav(wav, kometa_codec::WAV_FORMAT_IEEE_FLOAT, 2, 48000, 32, f32_bytes[..], false);
    var dec_f32, err_f32 = kometa_codec::wav_init(wav[..]);
    assert(kometa_codec::codec_ok(err_f32));
    assert(dec_f32.header.encoding == kometa_codec::WavSampleEncoding.Float32);

    var out: f32[4] = [9.0; 4];
    let rf = kometa_codec::wav_decode_chunk(dec_f32, wav[dec_f32.header.data_offset..], out[..]);
    assert(kometa_codec::codec_ok(rf.err));
    assert(rf.frames_written == 2);
    assert(approx_eq(out[0], -1.0, 1e-6));
    assert(approx_eq(out[1], 0.5, 1e-6));
    assert(out[2] == 0.0); // NaN sanitized
    assert(out[3] == 0.0); // +Inf sanitized

    // IEEE Float64: -0.25 (hi=0xBFD00000, lo=0), +0.75 (hi=0x3FE80000, lo=0), NaN (hi=0x7FF80000, lo=0)
    var f64_bytes: u8[..32] = [];
    push_u32_le(f64_bytes, 0); push_u32_le(f64_bytes, 0xBFD00000);
    push_u32_le(f64_bytes, 0); push_u32_le(f64_bytes, 0x3FE80000);
    push_u32_le(f64_bytes, 0); push_u32_le(f64_bytes, 0x7FF80000);

    build_simple_wav(wav, kometa_codec::WAV_FORMAT_IEEE_FLOAT, 1, 48000, 64, f64_bytes[..], false);
    var dec_f64, err_f64 = kometa_codec::wav_init(wav[..]);
    assert(kometa_codec::codec_ok(err_f64));
    assert(dec_f64.header.encoding == kometa_codec::WavSampleEncoding.Float64);

    var out3: f32[3] = [9.0; 3];
    let rf64 = kometa_codec::wav_decode_chunk(dec_f64, wav[dec_f64.header.data_offset..], out3[..]);
    assert(kometa_codec::codec_ok(rf64.err));
    assert(rf64.frames_written == 3);
    assert(approx_eq(out3[0], -0.25, 1e-6));
    assert(approx_eq(out3[1], 0.75, 1e-6));
    assert(out3[2] == 0.0);

    // WAVE_FORMAT_EXTENSIBLE (40-byte fmt chunk with IEEE Float 32-bit GUID)
    var ext_wav: u8[..256] = [];
    ext_wav.append("RIFF");
    push_u32_le(ext_wav, 68);
    ext_wav.append("WAVE");
    ext_wav.append("fmt ");
    push_u32_le(ext_wav, 40);
    push_u16_le(ext_wav, kometa_codec::WAV_FORMAT_EXTENSIBLE);
    push_u16_le(ext_wav, 1);     // mono
    push_u32_le(ext_wav, 48000); // sample rate
    push_u32_le(ext_wav, 192000);
    push_u16_le(ext_wav, 4);     // block_align
    push_u16_le(ext_wav, 32);    // bits_per_sample
    push_u16_le(ext_wav, 22);    // cbSize
    push_u16_le(ext_wav, 32);    // wValidBitsPerSample
    push_u32_le(ext_wav, 4);     // dwChannelMask
    push_u16_le(ext_wav, kometa_codec::WAV_FORMAT_IEEE_FLOAT);
    ext_wav.append(kometa_codec::WAV_SUBFORMAT_GUID_TAIL[..]);
    ext_wav.append("data");
    push_u32_le(ext_wav, 4);
    push_u32_le(ext_wav, 0x3F000000); // +0.5

    var dec_ext, err_ext = kometa_codec::wav_init(ext_wav[..]);
    assert(kometa_codec::codec_ok(err_ext));
    assert(dec_ext.header.encoding == kometa_codec::WavSampleEncoding.Float32);
    var out1: f32[1] = [0.0; 1];
    let rext = kometa_codec::wav_decode_chunk(dec_ext, ext_wav[dec_ext.header.data_offset..], out1[..]);
    assert(kometa_codec::codec_ok(rext.err));
    assert(rext.frames_written == 1);
    assert(approx_eq(out1[0], 0.5, 1e-6));
}

fn test_fail_closed_errors() {
    let _, e_short = kometa_codec::wav_parse_header("RIFF");
    assert(e_short == kometa_codec::CodecError.NeedMoreInput);

    let _, e_magic = kometa_codec::wav_parse_header("OggS0000WAVE");
    assert(e_magic == kometa_codec::CodecError.InvalidMagic);

    // Missing fmt before data
    var no_fmt: u8[..64] = [];
    no_fmt.append("RIFF");
    push_u32_le(no_fmt, 16);
    no_fmt.append("WAVE");
    no_fmt.append("data");
    push_u32_le(no_fmt, 0);
    let _, e_nofmt = kometa_codec::wav_parse_header(no_fmt[..]);
    assert(e_nofmt == kometa_codec::CodecError.InvalidHeader);

    // Unsupported format tag (0x0055 MP3-in-WAV)
    var bad_fmt: u8[..128] = [];
    let dummy: u8[4] = [0, 0, 0, 0];
    build_simple_wav(bad_fmt, 0x0055, 2, 44100, 16, dummy[..], false);
    let _, e_unsup = kometa_codec::wav_parse_header(bad_fmt[..]);
    assert(e_unsup == kometa_codec::CodecError.UnsupportedFormat);

    // OutputBufferTooSmall (stereo needs >= 2 floats)
    var good: u8[..128] = [];
    build_simple_wav(good, kometa_codec::WAV_FORMAT_PCM, 2, 44100, 16, dummy[..], false);
    var dec, err = kometa_codec::wav_init(good[..]);
    assert(kometa_codec::codec_ok(err));
    var tiny_out: f32[1] = [0.0; 1];
    let r_tiny = kometa_codec::wav_decode_chunk(dec, good[dec.header.data_offset..], tiny_out[..]);
    assert(r_tiny.err == kometa_codec::CodecError.OutputBufferTooSmall);
}

fn main() {
    test_header_skip_junk_and_u8_i16();
    test_i24_i32_and_chunk_splits();
    test_ieee_float32_and_float64_and_extensible();
    test_fail_closed_errors();
    print("codec wav tests ok\n");
}
