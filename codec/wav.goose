// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation RIFF/WAVE & RF64 header parser and streaming decoder.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero C shims, zero libm.
namespace kometa_codec;

import std;
import binary;
import .types;
import .aiff;
import .adpcm;

// Standard RIFF/WAVE format tags (`wFormatTag` and `WAVEFORMATEXTENSIBLE` subformat tag).
const WAV_FORMAT_PCM:        u16 = 1;
const WAV_FORMAT_ADPCM:      u16 = 2;      // Microsoft ADPCM (`0x0002`)
const WAV_FORMAT_MS_ADPCM:   u16 = 2;      // Alias for `WAV_FORMAT_ADPCM`
const WAV_FORMAT_IEEE_FLOAT: u16 = 3;
const WAV_FORMAT_ALAW:       u16 = 6;      // ITU-T G.711 A-law (`0x0006`)
const WAV_FORMAT_MULAW:      u16 = 7;      // ITU-T G.711 mu-law (`0x0007`)
const WAV_FORMAT_DVI_ADPCM:  u16 = 0x0011; // Intel/DVI IMA ADPCM (`0x0011`)
const WAV_FORMAT_IMA_ADPCM:  u16 = 0x0011; // Alias for `WAV_FORMAT_DVI_ADPCM`
const WAV_FORMAT_EXTENSIBLE: u16 = 0xFFFE;

// Validation bounds for RIFF/WAVE and RF64 headers.
const WAV_MIN_CHANNELS:        u16 = 1;
const WAV_MAX_CHANNELS:        u16 = 8;
const WAV_MIN_SAMPLE_RATE:     u32 = 1;
const WAV_MAX_SAMPLE_RATE:     u32 = 384000;
const WAV_RIFF_HEADER_SIZE:    i64 = 12;
const WAV_CHUNK_HEADER_SIZE:   i64 = 8;
const WAV_FMT_MIN_SIZE:        u32 = 16;
const WAV_FMT_EXTENSIBLE_SIZE: u32 = 40;
const WAV_EXTENSIBLE_MIN_CB:   u16 = 22;
const WAV_DS64_MIN_SIZE:       u32 = 28;
const WAV_FACT_MIN_SIZE:       u32 = 4;
const WAV_SIZE32_SENTINEL:     u32 = 0xFFFF_FFFF;

// Standard Microsoft `KSDATAFORMAT_SUBTYPE` GUID tail (bytes 2..16 of `{0000xxxx-0000-0010-8000-00AA00389B71}`).
const WAV_SUBFORMAT_GUID_TAIL: u8[14] = [
    0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00,
    0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];

// Full 16-byte `KSDATAFORMAT_SUBTYPE_*` GUIDs for `WAVE_FORMAT_EXTENSIBLE`.
const WAV_GUID_SUBTYPE_ADPCM: u8[16] = [
    0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];
const WAV_GUID_SUBTYPE_ALAW: u8[16] = [
    0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];
const WAV_GUID_SUBTYPE_MULAW: u8[16] = [
    0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];
const WAV_GUID_SUBTYPE_IMA_ADPCM: u8[16] = [
    0x11, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
    0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];

// Exact power-of-two inverse full-scale constants for integer PCM normalization.
const WAV_INV_U8:      f32 = 1.0 / 128.0;
const WAV_INV_I16:     f32 = 1.0 / 32768.0;
const WAV_INV_I24:     f32 = 1.0 / 8388608.0;
const WAV_INV_I32_F64: f64 = 1.0 / 2147483648.0;

// Supported WAV PCM, IEEE floating-point, G.711, and ADPCM sample encodings.
enum WavSampleEncoding {
    Unknown,
    PcmU8,
    PcmI16,
    PcmI24,
    PcmI32,
    Float32,
    Float64,
    G711Alaw,
    G711Ulaw,
    MsAdpcm,
    ImaAdpcm,
}

// Parsed RIFF/WAVE or RF64 stream metadata and data-chunk location.
struct WavHeader {
    info:              AudioStreamInfo   = AudioStreamInfo { .. },
    encoding:          WavSampleEncoding = WavSampleEncoding.Unknown,
    block_align:       u16               = 0,
    samples_per_block: u16               = 0,
    adpcm_coeffs:      AdpcmMsCoefTable  = AdpcmMsCoefTable { .. },
    is_rf64:           bool              = false,
    have_fact:         bool              = false,
    data_offset:       i64               = 0,
    data_size:         u64               = 0,
}

// Streaming RIFF/WAVE / RF64 decoder tracking progress through the `"data"` payload.
struct WavDecoder {
    header:          WavHeader = WavHeader { .. },
    bytes_read:      u64       = 0,
    frames_decoded:  u64       = 0,
    block_frame_off: u16       = 0,
    initialized:     bool      = false,
}

// Returns true when `src[off..off+4]` matches the four-character chunk identifier `(c0, c1, c2, c3)`.
inline fn wav_match_fourcc(src: const u8[:], off: i64, c0: u8, c1: u8, c2: u8, c3: u8) -> bool {
    guard off >= 0 && off <= src.len - 4 else { return false; }
    return src[off] == c0 && src[off + 1] == c1 && src[off + 2] == c2 && src[off + 3] == c3;
}

// Reads a little-endian `u64` at `off` (caller ensures `off + 8 <= src.len`).
inline fn wav_read_le_u64(src: const u8[:], off: i64) -> u64 {
    let lo: u64 = codec_read_le_u32(src, off);
    let hi: u64 = codec_read_le_u32(src, off + 4);
    return lo | (hi << 32);
}

// Returns true when `src[off..off+14]` matches the standard `KSDATAFORMAT_SUBTYPE` GUID tail.
checkfree fn wav_match_guid_tail(src: const u8[:], off: i64) -> bool {
    guard src.len >= 14 && off >= 0 && off <= src.len - 14 else { return false; }
    let tail = src[off..off + 14];
    for i in 0..14 {
        if tail[i] != WAV_SUBFORMAT_GUID_TAIL[i] {
            return false;
        }
    }
    return true;
}

// Looks up a 64-bit chunk size override for `src[id_off..id_off+4]` in an RF64 `ds64` table.
fn wav_lookup_ds64_table(src: const u8[:], table_off: i64, table_len: u32, id_off: i64) -> u64, bool {
    guard id_off >= 0 && src.len - id_off >= 4 else { return 0, false; }
    let tlen: i64 = table_len;
    guard table_off >= 0 && tlen >= 0 && tlen <= (src.len - table_off) / 12 else { return 0, false; }
    let c0 = src[id_off];
    let c1 = src[id_off + 1];
    let c2 = src[id_off + 2];
    let c3 = src[id_off + 3];
    for i in 0..tlen {
        let ent = table_off + i * 12;
        if wav_match_fourcc(src, ent, c0, c1, c2, c3) {
            return wav_read_le_u64(src, ent + 4), true;
        }
    }
    return 0, false;
}

// Maps an effective `(format_tag, bits_per_sample)` pair to a `WavSampleEncoding`.
fn wav_resolve_encoding(format_tag: u16, bits_per_sample: u16) -> WavSampleEncoding, CodecError {
    if format_tag == WAV_FORMAT_PCM {
        if bits_per_sample == 8 { return WavSampleEncoding.PcmU8, CodecError.None; }
        if bits_per_sample == 16 { return WavSampleEncoding.PcmI16, CodecError.None; }
        if bits_per_sample == 24 { return WavSampleEncoding.PcmI24, CodecError.None; }
        if bits_per_sample == 32 { return WavSampleEncoding.PcmI32, CodecError.None; }
        return WavSampleEncoding.Unknown, CodecError.UnsupportedBitDepth;
    }
    if format_tag == WAV_FORMAT_IEEE_FLOAT {
        if bits_per_sample == 32 { return WavSampleEncoding.Float32, CodecError.None; }
        if bits_per_sample == 64 { return WavSampleEncoding.Float64, CodecError.None; }
        return WavSampleEncoding.Unknown, CodecError.UnsupportedBitDepth;
    }
    if format_tag == WAV_FORMAT_ALAW {
        if bits_per_sample == 8 { return WavSampleEncoding.G711Alaw, CodecError.None; }
        return WavSampleEncoding.Unknown, CodecError.UnsupportedBitDepth;
    }
    if format_tag == WAV_FORMAT_MULAW {
        if bits_per_sample == 8 { return WavSampleEncoding.G711Ulaw, CodecError.None; }
        return WavSampleEncoding.Unknown, CodecError.UnsupportedBitDepth;
    }
    if format_tag == WAV_FORMAT_ADPCM {
        if bits_per_sample == 4 { return WavSampleEncoding.MsAdpcm, CodecError.None; }
        return WavSampleEncoding.Unknown, CodecError.UnsupportedBitDepth;
    }
    if format_tag == WAV_FORMAT_IMA_ADPCM {
        if bits_per_sample == 4 { return WavSampleEncoding.ImaAdpcm, CodecError.None; }
        return WavSampleEncoding.Unknown, CodecError.UnsupportedBitDepth;
    }
    return WavSampleEncoding.Unknown, CodecError.UnsupportedFormat;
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

// Parses a `"fmt "` subchunk into `hdr`, validating channel count, sample rate, block align,
// `WAVE_FORMAT_EXTENSIBLE` GUIDs, and ADPCM `samples_per_block` / coefficient tables.
fn wav_parse_fmt(src: const u8[:], payload_off: i64, chunk_size_u32: u32, hdr: WavHeader&) -> CodecError {
    guard chunk_size_u32 >= WAV_FMT_MIN_SIZE else {
        return CodecError.InvalidHeader;
    }
    let chunk_size: i64 = chunk_size_u32;

    let format_tag = codec_read_le_u16(src, payload_off);
    let channels = codec_read_le_u16(src, payload_off + 2);
    let sample_rate = codec_read_le_u32(src, payload_off + 4);
    let block_align = codec_read_le_u16(src, payload_off + 12);
    let bits_per_sample = codec_read_le_u16(src, payload_off + 14);

    guard channels >= WAV_MIN_CHANNELS && channels <= WAV_MAX_CHANNELS else {
        return CodecError.UnsupportedChannelLayout;
    }
    guard sample_rate >= WAV_MIN_SAMPLE_RATE && sample_rate <= WAV_MAX_SAMPLE_RATE else {
        return CodecError.UnsupportedSampleRate;
    }

    var eff_tag:          u16 = format_tag;
    var ext_valid_or_spb: u16 = 0;
    var is_ext = false;
    var extra_off: i64 = payload_off + 18;
    var extra_len: i64 = 0;

    if format_tag == WAV_FORMAT_EXTENSIBLE {
        guard chunk_size_u32 >= WAV_FMT_EXTENSIBLE_SIZE else {
            return CodecError.InvalidHeader;
        }
        let cb_size = codec_read_le_u16(src, payload_off + 16);
        guard cb_size >= WAV_EXTENSIBLE_MIN_CB else {
            return CodecError.InvalidHeader;
        }
        guard cb_size <= chunk_size - 18 else {
            return CodecError.InvalidHeader;
        }
        ext_valid_or_spb = codec_read_le_u16(src, payload_off + 18);
        guard wav_match_guid_tail(src, payload_off + 26) else {
            return CodecError.UnsupportedFormat;
        }
        eff_tag = codec_read_le_u16(src, payload_off + 24);
        is_ext = true;
        extra_off = payload_off + WAV_FMT_EXTENSIBLE_SIZE;
        extra_len = (cb_size as i64) - WAV_EXTENSIBLE_MIN_CB;
    } else if chunk_size_u32 >= 18 {
        let cb_size = codec_read_le_u16(src, payload_off + 16);
        guard cb_size <= chunk_size - 18 else {
            return CodecError.InvalidHeader;
        }
        extra_len = cb_size;
    }

    let encoding, enc_err = wav_resolve_encoding(eff_tag, bits_per_sample);
    guard enc_err.ok() else {
        return enc_err;
    }

    let ch_i64: i64 = channels;
    if encoding == WavSampleEncoding.MsAdpcm {
        guard block_align >= 7 * ch_i64 else {
            return CodecError.InvalidHeader;
        }
        let max_blk_frames = adpcm_ms_block_frames(block_align, ch_i64, 65535);
        guard max_blk_frames >= 2 else {
            return CodecError.InvalidHeader;
        }
        var spb: u16 = 0;
        if is_ext {
            spb = ext_valid_or_spb;
            if extra_len > 0 {
                let coeffs, cerr = adpcm_ms_parse_coef_pairs(src[extra_off..extra_off + extra_len]);
                guard cerr.ok() else {
                    return cerr;
                }
                hdr.adpcm_coeffs = coeffs;
            } else {
                hdr.adpcm_coeffs = adpcm_ms_default_coeffs();
            }
        } else {
            guard chunk_size_u32 >= 18 else {
                return CodecError.InvalidHeader;
            }
            let coeffs, parsed_spb, perr = adpcm_ms_parse_fmt_extra(src[extra_off..extra_off + extra_len]);
            guard perr.ok() else {
                return perr;
            }
            spb = parsed_spb;
            hdr.adpcm_coeffs = coeffs;
        }
        guard spb >= 2 && spb <= max_blk_frames else {
            return CodecError.InvalidHeader;
        }
        hdr.samples_per_block = spb;
    } else if encoding == WavSampleEncoding.ImaAdpcm {
        guard block_align >= 4 * ch_i64 else {
            return CodecError.InvalidHeader;
        }
        let max_blk_frames = adpcm_ima_wav_block_frames(block_align, ch_i64, 65535);
        guard max_blk_frames >= 1 else {
            return CodecError.InvalidHeader;
        }
        var spb: u16 = 0;
        if is_ext {
            spb = ext_valid_or_spb;
        } else if extra_len >= 2 {
            spb = codec_read_le_u16(src, extra_off);
        } else if extra_len == 0 {
            spb = max_blk_frames as! u16;
        } else {
            return CodecError.InvalidHeader;
        }
        guard spb >= 1 && spb <= max_blk_frames else {
            return CodecError.InvalidHeader;
        }
        hdr.samples_per_block = spb;
    } else {
        if is_ext {
            guard ext_valid_or_spb <= bits_per_sample else {
                return CodecError.InvalidHeader;
            }
        }
        let bytes_per_sample:     u16 = bits_per_sample >> 3;
        let expected_block_align: u16 = channels * bytes_per_sample;
        guard block_align > 0 && block_align == expected_block_align else {
            return CodecError.InvalidHeader;
        }
    }

    hdr.info.format = AudioFormat.Wav;
    hdr.info.sample_rate = sample_rate;
    hdr.info.channels = channels as u8;
    hdr.info.bits_per_sample = bits_per_sample as u8;
    hdr.encoding = encoding;
    hdr.block_align = block_align;
    return CodecError.None;
}

fn wav_adpcm_total_frames(hdr: const WavHeader&, data_size_u64: u64, align_u64: u64) -> u64, CodecError {
    let spb_u64:     u64 = hdr.samples_per_block;
    let full_blocks: u64 = data_size_u64 / align_u64;
    let rem_bytes:   u64 = data_size_u64 % align_u64;
    guard spb_u64 == 0 || full_blocks <= 0xFFFF_FFFF_FFFF_FFFF / spb_u64 else {
        return 0, CodecError.InvalidHeader;
    }
    let full_f: u64 = full_blocks * spb_u64;
    if rem_bytes == 0 {
        return full_f, CodecError.None;
    }
    let rem_i64: i64 = rem_bytes as! i64;
    let rem_f: i64 = if hdr.encoding == WavSampleEncoding.MsAdpcm {
        adpcm_ms_block_frames(rem_i64, hdr.info.channels, hdr.samples_per_block)
    } else {
        adpcm_ima_wav_block_frames(rem_i64, hdr.info.channels, hdr.samples_per_block)
    };
    if rem_f <= 0 {
        return full_f, CodecError.None;
    }
    let rem_f_u64: u64 = rem_f as! u64;
    guard full_f <= 0xFFFF_FFFF_FFFF_FFFF - rem_f_u64 else {
        return 0, CodecError.InvalidHeader;
    }
    return full_f + rem_f_u64, CodecError.None;
}

fn wav_compute_max_frames(hdr: const WavHeader&, data_size_u64: u64, align_u64: u64) -> u64, CodecError {
    if hdr.encoding == WavSampleEncoding.MsAdpcm || hdr.encoding == WavSampleEncoding.ImaAdpcm {
        return wav_adpcm_total_frames(hdr, data_size_u64, align_u64);
    }
    return data_size_u64 / align_u64, CodecError.None;
}

// Computes total frame count for a parsed `"data"` payload, honoring `"fact"` and RF64 `"ds64"` counts.
fn wav_compute_total_frames(
    hdr:               const WavHeader&,
    data_size_u64:     u64,
    have_ds64:         bool,
    ds64_sample_count: u64,
    fact_samples:      u32,
) -> u64, CodecError {
    let align_u64: u64 = hdr.block_align;
    let max_frames, mf_err = wav_compute_max_frames(hdr, data_size_u64, align_u64);
    guard mf_err.ok() else { return 0, mf_err; }

    let has_fact = hdr.have_fact && (!hdr.is_rf64 || fact_samples != WAV_SIZE32_SENTINEL);
    let has_ds64_cnt = !has_fact && hdr.is_rf64 && have_ds64 && ds64_sample_count > 0;
    let has_declared = has_fact || has_ds64_cnt;
    let declared: u64 = if has_fact {
        fact_samples
    } else if has_ds64_cnt {
        ds64_sample_count
    } else {
        0
    };

    if has_declared && declared <= max_frames && (declared > 0 || data_size_u64 == 0) {
        return declared, CodecError.None;
    }
    return max_frames, CodecError.None;
}

fn wav_parse_chunk_len_i64(
    src:            const u8[:],
    pos:            i64,
    payload_off:    i64,
    chunk_size_u32: u32,
    is_rf64:        bool,
    have_ds64:      bool,
    ds64_table_off: i64,
    ds64_table_len: u32,
) -> i64, CodecError {
    if chunk_size_u32 == WAV_SIZE32_SENTINEL {
        guard is_rf64 && have_ds64 else {
            return 0, if is_rf64 { CodecError.InvalidHeader } else { CodecError.NeedMoreInput };
        }
        let found_sz, found = wav_lookup_ds64_table(src, ds64_table_off, ds64_table_len, pos);
        guard found else {
            return 0, CodecError.InvalidHeader;
        }
        let rem_i64: i64 = src.len - payload_off;
        let rem_u64: u64 = rem_i64 as u64;
        guard found_sz <= rem_u64 else {
            return 0, CodecError.NeedMoreInput;
        }
        let sz_i64:  i64 = found_sz as! i64;
        let pad_i64: i64 = sz_i64 & 1;
        guard pad_i64 <= rem_i64 - sz_i64 else {
            return 0, CodecError.NeedMoreInput;
        }
        return sz_i64, CodecError.None;
    }
    let rem_i64: i64 = src.len - payload_off;
    let sz_i64:  i64 = chunk_size_u32;
    guard sz_i64 <= rem_i64 else {
        return 0, CodecError.NeedMoreInput;
    }
    let pad_i64: i64 = sz_i64 & 1;
    guard pad_i64 <= rem_i64 - sz_i64 else {
        return 0, CodecError.NeedMoreInput;
    }
    return sz_i64, CodecError.None;
}

fn wav_finish_data_header(
    src:            const u8[:],
    hdr_in:         WavHeader,
    payload_off:    i64,
    chunk_size_u32: u32,
    is_rf64:        bool,
    have_ds64:      bool,
    ds64_data_off:  i64,
    fact_samples:   u32,
) -> WavHeader, CodecError {
    var hdr = hdr_in;
    if is_rf64 {
        guard have_ds64 && ds64_data_off >= 0 else {
            return WavHeader { .. }, CodecError.InvalidHeader;
        }
    }
    let ds64_data_size = if is_rf64 { wav_read_le_u64(src, ds64_data_off + 8) } else { 0 };
    let ds64_sample_count = if is_rf64 { wav_read_le_u64(src, ds64_data_off + 16) } else { 0 };
    let data_size_u64: u64 = if is_rf64 && chunk_size_u32 == WAV_SIZE32_SENTINEL {
        ds64_data_size
    } else {
        chunk_size_u32
    };
    let total_frames, tf_err = wav_compute_total_frames(
        hdr,
        data_size_u64,
        have_ds64,
        ds64_sample_count,
        fact_samples,
    );
    guard tf_err.ok() else {
        return WavHeader { .. }, tf_err;
    }
    hdr.data_offset = payload_off;
    hdr.data_size = data_size_u64;
    hdr.info.total_frames = total_frames;
    return hdr, CodecError.None;
}

// Parses a RIFF/WAVE or RF64 header up through the `"data"` chunk header.
// Skips unknown subchunks (`JUNK`, `LIST`, `bext`, `id3 `, etc.) respecting RIFF 16-bit word-alignment
// padding and RF64 `ds64` 64-bit size overrides, and supports PCM, IEEE Float, G.711, MS-ADPCM,
// IMA-ADPCM, and `WAVE_FORMAT_EXTENSIBLE`.
//
// Example:
//   let hdr, err = kometa_codec::wav_parse_header(wav_bytes);
//   if err.ok() {
//       let pcm = wav_bytes[hdr.data_offset..];
//   }
fn wav_parse_header(src: const u8[:]) -> WavHeader, CodecError {
    let slen = src.len;
    guard slen >= WAV_RIFF_HEADER_SIZE else {
        return WavHeader { .. }, CodecError.NeedMoreInput;
    }
    let is_riff = wav_match_fourcc(src, 0, 'R', 'I', 'F', 'F');
    let is_rf64 = wav_match_fourcc(src, 0, 'R', 'F', '6', '4');
    guard (is_riff || is_rf64) && wav_match_fourcc(src, 8, 'W', 'A', 'V', 'E') else {
        return WavHeader { .. }, CodecError.InvalidMagic;
    }

    var hdr = WavHeader { is_rf64: is_rf64, .. };
    var have_fmt = false;
    var have_ds64 = false;
    var ds64_data_off:  i64 = -1;
    var ds64_table_off: i64 = 0;
    var ds64_table_len: u32 = 0;
    var fact_samples:   u32 = 0;
    var pos:            i64 = WAV_RIFF_HEADER_SIZE;

    while pos < slen {
        guard slen - pos >= WAV_CHUNK_HEADER_SIZE else {
            return WavHeader { .. }, CodecError.NeedMoreInput;
        }
        let chunk_size_u32 = codec_read_le_u32(src, pos + 4);
        let payload_off = pos + WAV_CHUNK_HEADER_SIZE;

        if wav_match_fourcc(src, pos, 'd', 'a', 't', 'a') {
            guard have_fmt else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            return wav_finish_data_header(
                src, hdr, payload_off, chunk_size_u32, is_rf64, have_ds64, ds64_data_off, fact_samples,
            );
        }

        let chunk_size, cl_err = wav_parse_chunk_len_i64(
            src, pos, payload_off, chunk_size_u32, is_rf64, have_ds64, ds64_table_off, ds64_table_len,
        );
        guard cl_err.ok() else {
            return WavHeader { .. }, cl_err;
        }

        if wav_match_fourcc(src, pos, 'd', 's', '6', '4') {
            guard is_rf64 && !have_ds64 && chunk_size_u32 != WAV_SIZE32_SENTINEL else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            guard chunk_size_u32 >= WAV_DS64_MIN_SIZE else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            let ds64_size_i64: i64 = chunk_size_u32;
            let tbl_len = codec_read_le_u32(src, payload_off + 24);
            let max_entries: i64 = (ds64_size_i64 - WAV_DS64_MIN_SIZE) / 12;
            guard tbl_len <= max_entries else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            ds64_data_off = payload_off;
            ds64_table_off = payload_off + WAV_DS64_MIN_SIZE;
            ds64_table_len = tbl_len;
            have_ds64 = true;
        } else if wav_match_fourcc(src, pos, 'f', 'm', 't', ' ') {
            guard !have_fmt else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            guard chunk_size <= 0xFFFF_FFFF else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            let fmt_err = wav_parse_fmt(src, payload_off, chunk_size as! u32, hdr);
            guard fmt_err.ok() else {
                return WavHeader { .. }, fmt_err;
            }
            have_fmt = true;
        } else if wav_match_fourcc(src, pos, 'f', 'a', 'c', 't') {
            guard chunk_size >= WAV_FACT_MIN_SIZE else {
                return WavHeader { .. }, CodecError.InvalidHeader;
            }
            fact_samples = codec_read_le_u32(src, payload_off);
            hdr.have_fact = true;
        }

        pos = payload_off + chunk_size + (chunk_size & 1);
    }

    return WavHeader { .. }, CodecError.NeedMoreInput;
}

// Parses the RIFF/WAVE or RF64 header in `src` and returns an initialized streaming `WavDecoder`.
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
        header:          hdr,
        bytes_read:      0,
        frames_decoded:  0,
        block_frame_off: 0,
        initialized:     true,
    }, CodecError.None;
}

// Resets streaming read position and intra-block ADPCM frame cursor.
fn flush(dec: WavDecoder&) {
    dec.bytes_read = 0;
    dec.frames_decoded = 0;
    dec.block_frame_off = 0;
}

// Streams block-based WAV MS-ADPCM (`0x0002`) or IMA-ADPCM (`0x0011`) into `out_f32`.
// Advances `dec.bytes_read` and `bytes_consumed` only when a full block finishes decoding.
fn wav_decode_adpcm_chunk(
    dec:       WavDecoder&,
    pcm_bytes: const u8[:],
    out_f32:   f32[:],
    is_ms:     bool,
) -> DecodeResult {
    let ch:      i64 = dec.header.info.channels;
    let align:   i64 = dec.header.block_align;
    let spb:     i64 = dec.header.samples_per_block;
    let min_spb: i64 = if is_ms { 2 } else { 1 };
    let hdr_min: i64 = if is_ms { 7 * ch } else { 4 * ch };
    guard spb >= min_spb && align >= hdr_min else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }

    let out_cap_frames: i64 = out_f32.len / ch;
    guard out_cap_frames > 0 else {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.OutputBufferTooSmall };
    }

    if dec.bytes_read >= dec.header.data_size || dec.frames_decoded >= dec.header.info.total_frames {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }

    let rem_data_tot_u64:   u64 = dec.header.data_size - dec.bytes_read;
    let rem_tot_frames_u64: u64 = dec.header.info.total_frames - dec.frames_decoded;
    let max_data_i64: i64 = if rem_data_tot_u64 < 0x7FFF_FFFF_FFFF_FFFF {
        rem_data_tot_u64 as! i64
    } else {
        0x7FFF_FFFF_FFFF_FFFF
    };
    let rem_total_i64: i64 = if rem_tot_frames_u64 < 0x7FFF_FFFF_FFFF_FFFF {
        rem_tot_frames_u64 as! i64
    } else {
        0x7FFF_FFFF_FFFF_FFFF
    };
    let max_tot_frames_i64: i64 = if rem_total_i64 < out_cap_frames {
        rem_total_i64
    } else {
        out_cap_frames
    };

    var frames_written: i64 = 0;
    var bytes_consumed: i64 = 0;
    var src_off:        i64 = 0;

    while frames_written < max_tot_frames_i64 && bytes_consumed < max_data_i64 {
        let rem_data_i64 = max_data_i64 - bytes_consumed;
        if rem_data_i64 < hdr_min {
            break;
        }
        let blk_len: i64 = if rem_data_i64 < align { rem_data_i64 } else { align };
        if pcm_bytes.len - src_off < blk_len {
            if frames_written > 0 || bytes_consumed > 0 {
                break;
            }
            return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.NeedMoreInput };
        }

        let blk = pcm_bytes[src_off..src_off + blk_len];
        let blk_frames = if is_ms {
            adpcm_ms_block_frames(blk_len, ch, spb)
        } else {
            adpcm_ima_wav_block_frames(blk_len, ch, spb)
        };
        let start_f: i64 = dec.block_frame_off;
        if start_f >= blk_frames {
            dec.block_frame_off = 0;
            src_off += blk_len;
            bytes_consumed += blk_len;
            continue;
        }

        let rem_blk:  i64 = blk_frames - start_f;
        let rem_need: i64 = max_tot_frames_i64 - frames_written;
        let take:     i64 = if rem_blk < rem_need { rem_blk } else { rem_need };
        if take <= 0 {
            break;
        }

        let out_slice = out_f32[frames_written * ch..];
        var nf: i64 = 0;
        var perr = CodecError.None;
        if is_ms {
            nf, perr = adpcm_ms_decode_block(blk, ch, spb, dec.header.adpcm_coeffs, start_f, take, out_slice);
        } else {
            nf, perr = adpcm_ima_wav_decode_block(blk, ch, spb, start_f, take, out_slice);
        }
        guard perr.ok() else {
            if frames_written > 0 || bytes_consumed > 0 {
                break;
            }
            return DecodeResult { bytes_consumed: 0, frames_written: 0, err: perr };
        }

        frames_written += nf;
        let next_off = start_f + nf;
        if next_off >= blk_frames || frames_written >= rem_total_i64 {
            dec.block_frame_off = 0;
            src_off += blk_len;
            bytes_consumed += blk_len;
        } else {
            dec.block_frame_off = next_off as! u16;
        }
    }

    dec.bytes_read += bytes_consumed as u64;
    dec.frames_decoded += frames_written as u64;

    return DecodeResult {
        bytes_consumed: bytes_consumed,
        frames_written: frames_written,
        err:            CodecError.None,
    };
}

// Decodes complete whole frames from `pcm_bytes` into interleaved normalized `f32` samples in `out_f32`.
// Respects the remaining `"data"` chunk length (`header.data_size - bytes_read`), never consumes partial
// trailing frame bytes, supports G.711 A-law/mu-law and MS-ADPCM/IMA-ADPCM blocks, and sanitizes
// non-finite IEEE float samples to `0.0`.
//
// Example:
//   var out: f32[256] = [0.0; 256];
//   let res = dec.decode_chunk(wav_bytes[dec.header.data_offset..], out);
//   assert(res.err.ok());
fn decode_chunk(dec: WavDecoder&, pcm_bytes: const u8[:], out_f32: f32[:]) -> DecodeResult {
    guard dec.initialized && dec.header.block_align > 0 && dec.header.info.channels > 0 else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }

    if dec.header.encoding == WavSampleEncoding.MsAdpcm {
        return wav_decode_adpcm_chunk(dec, pcm_bytes, out_f32, true);
    }
    if dec.header.encoding == WavSampleEncoding.ImaAdpcm {
        return wav_decode_adpcm_chunk(dec, pcm_bytes, out_f32, false);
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
        G711Alaw => {
            pcm_decode_g711(src_slice, dst_slice, sample_count, true);
        },
        G711Ulaw => {
            pcm_decode_g711(src_slice, dst_slice, sample_count, false);
        },
        MsAdpcm => {
            return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.UnsupportedFormat };
        },
        ImaAdpcm => {
            return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.UnsupportedFormat };
        },
        Unknown => {
            return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.UnsupportedFormat };
        },
    }

    dec.bytes_read += bytes_to_consume as u64;
    dec.frames_decoded += frames_to_decode as u64;
    return DecodeResult {
        bytes_consumed: bytes_to_consume,
        frames_written: frames_to_decode,
        err:            CodecError.None,
    };
}

// Seeks to `target_frame` (clamped to `header.info.total_frames`) in O(1) time.
// Updates `dec.bytes_read`, `dec.frames_decoded`, and `dec.block_frame_off`, and returns
// `(actual_frame, data_byte_offset, err)`.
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
    let align_u64: u64 = dec.header.block_align;

    if dec.header.encoding == WavSampleEncoding.MsAdpcm || dec.header.encoding == WavSampleEncoding.ImaAdpcm {
        let spb_u64: u64 = dec.header.samples_per_block;
        guard spb_u64 > 0 else {
            return 0, 0, CodecError.InvalidHeader;
        }
        let blk_idx:  u64 = actual / spb_u64;
        let blk_off:  u64 = actual % spb_u64;
        let max_blks: u64 = 0x7FFF_FFFF_FFFF_FFFF / align_u64;
        guard blk_idx <= max_blks else {
            return 0, 0, CodecError.InvalidHeader;
        }
        let byte_off_u64: u64 = blk_idx * align_u64;
        guard byte_off_u64 <= dec.header.data_size else {
            return 0, 0, CodecError.InvalidHeader;
        }
        dec.bytes_read = byte_off_u64;
        dec.frames_decoded = actual;
        dec.block_frame_off = blk_off as! u16;
        return actual, byte_off_u64 as! i64, CodecError.None;
    }

    let max_frames: u64 = 0x7FFF_FFFF_FFFF_FFFF / align_u64;
    guard actual <= max_frames else {
        return 0, 0, CodecError.InvalidHeader;
    }
    let byte_off_u64: u64 = actual * align_u64;
    guard byte_off_u64 <= dec.header.data_size else {
        return 0, 0, CodecError.InvalidHeader;
    }
    dec.bytes_read = byte_off_u64;
    dec.frames_decoded = actual;
    dec.block_frame_off = 0;
    return actual, byte_off_u64 as! i64, CodecError.None;
}
