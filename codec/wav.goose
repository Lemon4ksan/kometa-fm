// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation RIFF/WAVE header parser and streaming PCM-to-f32 decoder.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero C shims, zero libm.
namespace kometa_codec;

import std;
import binary;
import .types;

// Standard RIFF/WAVE format tags (`wFormatTag` and `WAVEFORMATEXTENSIBLE` subformat tag).
const WAV_FORMAT_PCM:        u16 = 1;
const WAV_FORMAT_IEEE_FLOAT: u16 = 3;
const WAV_FORMAT_EXTENSIBLE: u16 = 0xFFFE;

// Validation bounds for RIFF/WAVE headers.
const WAV_MIN_CHANNELS:        u16 = 1;
const WAV_MAX_CHANNELS:        u16 = 8;
const WAV_MIN_SAMPLE_RATE:     u32 = 1;
const WAV_MAX_SAMPLE_RATE:     u32 = 384000;
const WAV_RIFF_HEADER_SIZE:    i64 = 12;
const WAV_CHUNK_HEADER_SIZE:   i64 = 8;
const WAV_FMT_MIN_SIZE:        u32 = 16;
const WAV_FMT_EXTENSIBLE_SIZE: u32 = 40;
const WAV_EXTENSIBLE_MIN_CB:   u16 = 22;

// Standard Microsoft `KSDATAFORMAT_SUBTYPE` GUID tail (bytes 2..16 of `{0000xxxx-0000-0010-8000-00AA00389B71}`).
const WAV_SUBFORMAT_GUID_TAIL: u8[14] = [
    0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00,
    0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];

// Exact power-of-two inverse full-scale constants for integer PCM normalization.
const WAV_INV_U8:      f32 = 1.0 / 128.0;
const WAV_INV_I16:     f32 = 1.0 / 32768.0;
const WAV_INV_I24:     f32 = 1.0 / 8388608.0;
const WAV_INV_I32_F64: f64 = 1.0 / 2147483648.0;

// Exact power-of-two factors for pure-Goose IEEE-754 binary32/binary64 decoding.
const WAV_POW2_P1:  f64 = 2.0;
const WAV_POW2_P2:  f64 = 4.0;
const WAV_POW2_P4:  f64 = 16.0;
const WAV_POW2_P8:  f64 = 256.0;
const WAV_POW2_P16: f64 = 65536.0;
const WAV_POW2_P32: f64 = 4294967296.0;
const WAV_POW2_P64: f64 = 4294967296.0 * 4294967296.0;

const WAV_POW2_N1:  f64 = 0.5;
const WAV_POW2_N2:  f64 = 0.25;
const WAV_POW2_N4:  f64 = 0.0625;
const WAV_POW2_N8:  f64 = 1.0 / 256.0;
const WAV_POW2_N16: f64 = 1.0 / 65536.0;
const WAV_POW2_N32: f64 = 1.0 / 4294967296.0;
const WAV_POW2_N64: f64 = 1.0 / (4294967296.0 * 4294967296.0);

// Supported WAV PCM and IEEE floating-point sample encodings.
enum WavSampleEncoding {
    Unknown,
    PcmU8,
    PcmI16,
    PcmI24,
    PcmI32,
    Float32,
    Float64,
}

// Parsed RIFF/WAVE stream metadata and data-chunk location.
struct WavHeader {
    info:        AudioStreamInfo   = AudioStreamInfo { .. },
    encoding:    WavSampleEncoding = WavSampleEncoding.Unknown,
    block_align: u16               = 0,
    data_offset: i64               = 0,
    data_size:   u64               = 0,
}

// Streaming RIFF/WAVE decoder tracking progress through the `"data"` payload.
struct WavDecoder {
    header:      WavHeader = WavHeader { .. },
    bytes_read:  u64       = 0,
    initialized: bool      = false,
}

// Returns true when `src[off..off+4]` matches the four-character chunk identifier `(c0, c1, c2, c3)`.
inline fn wav_match_fourcc(src: const u8[:], off: i64, c0: u8, c1: u8, c2: u8, c3: u8) -> bool {
    guard off >= 0 && off <= src.len && src.len - off >= 4 else { return false; }
    return src[off] == c0 && src[off + 1] == c1 && src[off + 2] == c2 && src[off + 3] == c3;
}

// Returns true when `src[off..off+14]` matches the standard `KSDATAFORMAT_SUBTYPE` GUID tail.
fn wav_match_guid_tail(src: const u8[:], off: i64) -> bool {
    guard off >= 0 && off <= src.len && src.len - off >= 14 else { return false; }
    for i in 0..14 {
        if src[off + i] != WAV_SUBFORMAT_GUID_TAIL[i] {
            return false;
        }
    }
    return true;
}

// Maps an effective `(format_tag, bits_per_sample)` pair to a `WavSampleEncoding`.
fn wav_resolve_encoding(format_tag: u16, bits_per_sample: u16) -> WavSampleEncoding, CodecError {
    if format_tag == WAV_FORMAT_PCM {
        if bits_per_sample == 8 {
            return WavSampleEncoding.PcmU8, CodecError.None;
        }
        if bits_per_sample == 16 {
            return WavSampleEncoding.PcmI16, CodecError.None;
        }
        if bits_per_sample == 24 {
            return WavSampleEncoding.PcmI24, CodecError.None;
        }
        if bits_per_sample == 32 {
            return WavSampleEncoding.PcmI32, CodecError.None;
        }
        return WavSampleEncoding.Unknown, CodecError.UnsupportedBitDepth;
    }
    if format_tag == WAV_FORMAT_IEEE_FLOAT {
        if bits_per_sample == 32 {
            return WavSampleEncoding.Float32, CodecError.None;
        }
        if bits_per_sample == 64 {
            return WavSampleEncoding.Float64, CodecError.None;
        }
        return WavSampleEncoding.Unknown, CodecError.UnsupportedBitDepth;
    }
    return WavSampleEncoding.Unknown, CodecError.UnsupportedFormat;
}

// Multiplies `x` by `2^exp` exactly in `f64` without libm or rounding error.
inline fn wav_scale_pow2_f64(x: f64, exp: i32) -> f64 {
    var val = x;
    if exp > 0 {
        var e = exp;
        while e >= 64 {
            val *= WAV_POW2_P64;
            e -= 64;
        }
        if (e & 32) != 0 { val *= WAV_POW2_P32; }
        if (e & 16) != 0 { val *= WAV_POW2_P16; }
        if (e & 8) != 0 { val *= WAV_POW2_P8; }
        if (e & 4) != 0 { val *= WAV_POW2_P4; }
        if (e & 2) != 0 { val *= WAV_POW2_P2; }
        if (e & 1) != 0 { val *= WAV_POW2_P1; }
    } else if exp < 0 {
        var e = -exp;
        while e >= 64 {
            val *= WAV_POW2_N64;
            e -= 64;
        }
        if (e & 32) != 0 { val *= WAV_POW2_N32; }
        if (e & 16) != 0 { val *= WAV_POW2_N16; }
        if (e & 8) != 0 { val *= WAV_POW2_N8; }
        if (e & 4) != 0 { val *= WAV_POW2_N4; }
        if (e & 2) != 0 { val *= WAV_POW2_N2; }
        if (e & 1) != 0 { val *= WAV_POW2_N1; }
    }
    return val;
}

// Decodes an IEEE-754 binary32 bit pattern into a finite `f32` via `binary::f32_of_bits`.
// Sanitizes NaN and +/-Inf to `0.0`.
inline fn wav_f32_from_bits(bits: u32) -> f32 {
    if (bits & 0x7F800000) == 0x7F800000 {
        return 0.0;
    }
    return binary::f32_of_bits(bits);
}

// Decodes a little-endian IEEE-754 binary64 bit pattern `(lo, hi)` into a finite `f32`.
// Sanitizes NaN, +/-Inf, and f32 overflow to `0.0`.
inline fn wav_f32_from_f64_bits(lo: u32, hi: u32) -> f32 {
    if (hi & 0x7FF00000) == 0x7FF00000 {
        return 0.0;
    }
    let bits: u64 = lo | ((hi as u64) << 32);
    let res:  f32 = binary::f64_of_bits(bits) as f32;
    if (res - res) != 0.0 {
        return 0.0;
    }
    return res;
}

// Converts `sample_count` unsigned 8-bit PCM samples (`[0..255]`) to normalized `f32`.
checkfree fn wav_decode_pcm_u8(src: const u8[:], out: f32[:], sample_count: i64) {
    guard sample_count >= 0 && sample_count <= out.len && sample_count <= src.len else { return; }
    for i in 0..sample_count {
        let b: i32 = src[i];
        out[i] = (b - 128) * WAV_INV_U8;
    }
}

// Converts `sample_count` little-endian signed 16-bit PCM samples to normalized `f32`.
checkfree fn wav_decode_pcm_i16(src: const u8[:], out: f32[:], sample_count: i64) {
    guard sample_count >= 0 && sample_count <= out.len else { return; }
    var si: i64 = 0;
    for i in 0..sample_count {
        let p = si;
        guard p >= 0 && p < src.len else { return; }
        guard p + 1 < src.len else { return; }
        let b0: u16 = src[p];
        let b1: u16 = src[p + 1];
        let s:  i16 = (b0 | (b1 << 8)) as! i16;
        out[i] = s * WAV_INV_I16;
        si = p + 2;
    }
}

// Converts `sample_count` little-endian signed 24-bit PCM samples to normalized `f32`.
checkfree fn wav_decode_pcm_i24(src: const u8[:], out: f32[:], sample_count: i64) {
    guard sample_count >= 0 && sample_count <= out.len else { return; }
    var si: i64 = 0;
    for i in 0..sample_count {
        let p = si;
        guard p >= 0 && p < src.len else { return; }
        guard p + 2 < src.len else { return; }
        let b0:      u32 = src[p];
        let b1:      u32 = src[p + 1];
        let b2:      u32 = src[p + 2];
        let raw_u32: u32 = b0 | (b1 << 8) | (b2 << 16);
        let raw_i64: i64 = raw_u32;
        let s:       i64 = if (raw_u32 & 0x800000) != 0 { raw_i64 - 0x1000000 } else { raw_i64 };
        out[i] = s * WAV_INV_I24;
        si = p + 3;
    }
}

// Converts `sample_count` little-endian signed 32-bit PCM samples to normalized `f32`.
checkfree fn wav_decode_pcm_i32(src: const u8[:], out: f32[:], sample_count: i64) {
    guard sample_count >= 0 && sample_count <= out.len else { return; }
    var si: i64 = 0;
    for i in 0..sample_count {
        let p = si;
        guard p >= 0 && p < src.len else { return; }
        guard p + 3 < src.len else { return; }
        let b0: u32 = src[p];
        let b1: u32 = src[p + 1];
        let b2: u32 = src[p + 2];
        let b3: u32 = src[p + 3];
        let s:  i32 = (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) as! i32;
        out[i] = (s * WAV_INV_I32_F64) as f32;
        si = p + 4;
    }
}

// Converts `sample_count` little-endian IEEE-754 32-bit float samples to finite `f32`.
checkfree fn wav_decode_float32(src: const u8[:], out: f32[:], sample_count: i64) {
    guard sample_count >= 0 && sample_count <= out.len else { return; }
    var si: i64 = 0;
    for i in 0..sample_count {
        let p = si;
        guard p >= 0 && p < src.len else { return; }
        guard p + 3 < src.len else { return; }
        let b0:   u32 = src[p];
        let b1:   u32 = src[p + 1];
        let b2:   u32 = src[p + 2];
        let b3:   u32 = src[p + 3];
        let bits: u32 = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
        out[i] = wav_f32_from_bits(bits);
        si = p + 4;
    }
}

// Converts `sample_count` little-endian IEEE-754 64-bit float samples to finite `f32`.
checkfree fn wav_decode_float64(src: const u8[:], out: f32[:], sample_count: i64) {
    guard sample_count >= 0 && sample_count <= out.len else { return; }
    var si: i64 = 0;
    for i in 0..sample_count {
        let p = si;
        guard p >= 0 && p < src.len else { return; }
        guard p + 7 < src.len else { return; }
        let b0: u32 = src[p];
        let b1: u32 = src[p + 1];
        let b2: u32 = src[p + 2];
        let b3: u32 = src[p + 3];
        let b4: u32 = src[p + 4];
        let b5: u32 = src[p + 5];
        let b6: u32 = src[p + 6];
        let b7: u32 = src[p + 7];
        let lo: u32 = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
        let hi: u32 = b4 | (b5 << 8) | (b6 << 16) | (b7 << 24);
        out[i] = wav_f32_from_f64_bits(lo, hi);
        si = p + 8;
    }
}

// Parses a RIFF/WAVE header up through the `"data"` chunk header.
// Skips unknown subchunks (`JUNK`, `LIST`, `fact`, `bext`, `id3 `, etc.) respecting
// RIFF 16-bit word-alignment padding, and supports PCM, IEEE Float, and `WAVE_FORMAT_EXTENSIBLE`.
//
// Example:
//   let hdr, err = kometa_codec::wav_parse_header(wav_bytes);
//   if err.ok() {
//       let pcm = wav_bytes[hdr.data_offset..];
//   }
fn wav_parse_header(src: const u8[:]) -> WavHeader, CodecError {
    guard src.len >= WAV_RIFF_HEADER_SIZE else {
        return WavHeader { .. }, CodecError.NeedMoreInput;
    }
    guard wav_match_fourcc(src, 0, 'R', 'I', 'F', 'F') &&
          wav_match_fourcc(src, 8, 'W', 'A', 'V', 'E') else {
        return WavHeader { .. }, CodecError.InvalidMagic;
    }

    var hdr = WavHeader { .. };
    var have_fmt = false;
    var pos: i64 = WAV_RIFF_HEADER_SIZE;

    while pos < src.len {
        guard src.len - pos >= WAV_CHUNK_HEADER_SIZE else {
            return WavHeader { .. }, CodecError.NeedMoreInput;
        }
        let chunk_size_u32 = codec_read_le_u32(src, pos + 4);
        let payload_off = pos + WAV_CHUNK_HEADER_SIZE;
        let chunk_size: i64 = chunk_size_u32;

        if wav_match_fourcc(src, pos, 'f', 'm', 't', ' ') {
            guard !have_fmt else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            guard chunk_size <= src.len - payload_off else {
                return WavHeader { .. }, CodecError.NeedMoreInput;
            }
            guard chunk_size_u32 >= WAV_FMT_MIN_SIZE else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }

            let format_tag = codec_read_le_u16(src, payload_off);
            let channels = codec_read_le_u16(src, payload_off + 2);
            let sample_rate = codec_read_le_u32(src, payload_off + 4);
            let block_align = codec_read_le_u16(src, payload_off + 12);
            let bits_per_sample = codec_read_le_u16(src, payload_off + 14);

            guard channels >= WAV_MIN_CHANNELS && channels <= WAV_MAX_CHANNELS else {
                return WavHeader { .. }, CodecError.UnsupportedChannelLayout;
            }
            guard sample_rate >= WAV_MIN_SAMPLE_RATE && sample_rate <= WAV_MAX_SAMPLE_RATE else {
                return WavHeader { .. }, CodecError.UnsupportedSampleRate;
            }

            var eff_tag: u16 = format_tag;
            if format_tag == WAV_FORMAT_EXTENSIBLE {
                guard chunk_size_u32 >= WAV_FMT_EXTENSIBLE_SIZE else {
                    return WavHeader { .. }, CodecError.InvalidHeader;
                }
                let cb_size = codec_read_le_u16(src, payload_off + 16);
                guard cb_size >= WAV_EXTENSIBLE_MIN_CB else {
                    return WavHeader { .. }, CodecError.InvalidHeader;
                }
                let valid_bits = codec_read_le_u16(src, payload_off + 18);
                guard valid_bits <= bits_per_sample else {
                    return WavHeader { .. }, CodecError.InvalidHeader;
                }
                guard wav_match_guid_tail(src, payload_off + 26) else {
                    return WavHeader { .. }, CodecError.UnsupportedFormat;
                }
                eff_tag = codec_read_le_u16(src, payload_off + 24);
            }

            let encoding, enc_err = wav_resolve_encoding(eff_tag, bits_per_sample);
            guard enc_err.ok() else {
                return WavHeader { .. }, enc_err;
            }

            let bytes_per_sample:     u16 = bits_per_sample >> 3;
            let expected_block_align: u16 = channels * bytes_per_sample;
            guard block_align > 0 && block_align == expected_block_align else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }

            hdr.info.format = AudioFormat.Wav;
            hdr.info.sample_rate = sample_rate;
            hdr.info.channels = channels as u8;
            hdr.info.bits_per_sample = bits_per_sample as u8;
            hdr.encoding = encoding;
            hdr.block_align = block_align;
            have_fmt = true;
        } else if wav_match_fourcc(src, pos, 'd', 'a', 't', 'a') {
            guard have_fmt else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            let data_size_u64:   u64 = chunk_size_u32;
            let block_align_u64: u64 = hdr.block_align;
            hdr.data_offset = payload_off;
            hdr.data_size = data_size_u64;
            hdr.info.total_frames = data_size_u64 / block_align_u64;
            return hdr, CodecError.None;
        }

        let pad_byte: i64 = chunk_size & 1;
        let skip:     i64 = chunk_size + pad_byte;
        guard skip <= src.len - payload_off else {
            return WavHeader { .. }, CodecError.NeedMoreInput;
        }
        pos = payload_off + skip;
    }

    return WavHeader { .. }, CodecError.NeedMoreInput;
}

// Parses the RIFF/WAVE header in `src` and returns an initialized streaming `WavDecoder`.
//
// Example:
//   var dec, err = kometa_codec::wav_init(wav_bytes);
//   assert(err.ok());
fn wav_init(src: const u8[:]) -> WavDecoder, CodecError {
    let hdr, err = wav_parse_header(src);
    guard err.ok() else {
        return WavDecoder { .. }, err;
    }
    return WavDecoder {
        header:      hdr,
        bytes_read:  0,
        initialized: true,
    }, CodecError.None;
}

// Decodes complete whole frames from `pcm_bytes` into interleaved normalized `f32` samples in `out_f32`.
// Respects the remaining `"data"` chunk length (`header.data_size - bytes_read`), never consumes partial
// trailing frame bytes, and sanitizes non-finite IEEE float samples to `0.0`.
//
// Example:
//   var out: f32[256] = [0.0; 256];
//   let res = dec.decode_chunk(wav_bytes[dec.header.data_offset..], out);
//   assert(res.err.ok());
fn decode_chunk(dec: WavDecoder&, pcm_bytes: const u8[:], out_f32: f32[:]) -> DecodeResult {
    guard dec.initialized && dec.header.block_align > 0 && dec.header.info.channels > 0 else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }

    if dec.bytes_read >= dec.header.data_size {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }

    let rem_data_u64:    u64 = dec.header.data_size - dec.bytes_read;
    let block_align_i64: i64 = dec.header.block_align;
    let block_align_u64: u64 = dec.header.block_align;
    let channels_i64:    i64 = dec.header.info.channels;

    if rem_data_u64 < block_align_u64 {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }

    let pcm_len_u64:     u64 = pcm_bytes.len as u64;
    let avail_bytes_u64: u64 = if pcm_len_u64 < rem_data_u64 { pcm_len_u64 } else { rem_data_u64 };
    let avail_bytes:     i64 = avail_bytes_u64 as i64;
    let avail_frames:    i64 = avail_bytes / block_align_i64;

    if avail_frames == 0 {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.NeedMoreInput };
    }

    let out_cap_frames: i64 = out_f32.len / channels_i64;
    guard out_cap_frames > 0 else {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.OutputBufferTooSmall };
    }

    let frames_to_decode: i64 = if avail_frames < out_cap_frames { avail_frames } else { out_cap_frames };
    let sample_count:     i64 = frames_to_decode * channels_i64;
    let bytes_to_consume: i64 = frames_to_decode * block_align_i64;
    let src_slice = pcm_bytes[0..bytes_to_consume];
    let dst_slice = out_f32[0..sample_count];

    match dec.header.encoding {
        PcmU8 => {
            wav_decode_pcm_u8(src_slice, dst_slice, sample_count);
        },
        PcmI16 => {
            wav_decode_pcm_i16(src_slice, dst_slice, sample_count);
        },
        PcmI24 => {
            wav_decode_pcm_i24(src_slice, dst_slice, sample_count);
        },
        PcmI32 => {
            wav_decode_pcm_i32(src_slice, dst_slice, sample_count);
        },
        Float32 => {
            wav_decode_float32(src_slice, dst_slice, sample_count);
        },
        Float64 => {
            wav_decode_float64(src_slice, dst_slice, sample_count);
        },
        Unknown => {
            return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.UnsupportedFormat };
        },
    }

    dec.bytes_read += bytes_to_consume as u64;
    return DecodeResult {
        bytes_consumed: bytes_to_consume,
        frames_written: frames_to_decode,
        err:            CodecError.None,
    };
}

// Seeks to `target_frame` (clamped to `header.info.total_frames`) in O(1) time.
// Updates `dec.bytes_read` and returns `(actual_frame, data_byte_offset, err)`.
//
// Example:
//   let frame, data_off, err = wav_dec.seek_to_frame(4800);
//   // caller repositions pcm slice to `hdr.data_offset + data_off`
fn seek_to_frame(dec: WavDecoder&, target_frame: u64) -> u64, i64, CodecError {
    guard dec.initialized && dec.header.block_align > 0 else {
        return 0, 0, CodecError.InvalidHeader;
    }
    let total = dec.header.info.total_frames;
    let actual = if target_frame > total { total } else { target_frame };
    let align_u64:  u64 = dec.header.block_align;
    let max_frames: u64 = 0x7FFF_FFFF_FFFF_FFFF / align_u64;
    guard actual <= max_frames else {
        return 0, 0, CodecError.InvalidHeader;
    }
    let byte_off_u64: u64 = actual * align_u64;
    guard byte_off_u64 <= dec.header.data_size else {
        return 0, 0, CodecError.InvalidHeader;
    }
    dec.bytes_read = byte_off_u64;
    return actual, byte_off_u64 as! i64, CodecError.None;
}
