// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation AIFF / AIFF-C header parser, multi-format PCM sample decoder,
// and streaming decoder. Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap, zero libm.
namespace kometa_codec;

import std;
import binary;
import .types;
import .adpcm;

// Supported raw PCM and G.711 sample encodings shared across AIFF/AIFC and MP4 LPCM.
enum PcmSampleEncoding {
    Unknown,
    PcmI8,
    PcmU8,
    PcmI16Le,
    PcmI16Be,
    PcmI24Le,
    PcmI24Be,
    PcmI32Le,
    PcmI32Be,
    Float32Le,
    Float32Be,
    Float64Le,
    Float64Be,
    G711Ulaw,
    G711Alaw,
}

const AIFF_FORM_HEADER_SIZE:  i64 = 12;
const AIFF_CHUNK_HEADER_SIZE: i64 = 8;
const AIFF_FVER_MIN_SIZE:     u32 = 4;
const AIFF_COMM_MIN_SIZE:     u32 = 18;
const AIFC_COMM_MIN_SIZE:     u32 = 22;
const AIFF_SSND_HEADER_SIZE:  u32 = 8;
const AIFF_MIN_CHANNELS:      u16 = 1;
const AIFF_MAX_CHANNELS:      u16 = 8;
const AIFF_MIN_SAMPLE_RATE:   u32 = 1;
const AIFF_MAX_SAMPLE_RATE:   u32 = 768000;

const AIFF_COMP_NONE:            u32 = 0x4E4F4E45; // "NONE"
const AIFF_COMP_TWOS:            u32 = 0x74776F73; // "twos"
const AIFF_COMP_SOWT:            u32 = 0x736F7774; // "sowt"
const AIFF_COMP_RAW:             u32 = 0x72617720; // "raw "
const AIFF_COMP_FL32:            u32 = 0x666C3332; // "fl32"
const AIFF_COMP_FL32_UC:         u32 = 0x464C3332; // "FL32"
const AIFF_COMP_FL64:            u32 = 0x666C3634; // "fl64"
const AIFF_COMP_FL64_UC:         u32 = 0x464C3634; // "FL64"
const AIFF_COMP_ULAW:            u32 = 0x756C6177; // "ulaw"
const AIFF_COMP_ULAW_UC:         u32 = 0x554C4157; // "ULAW"
const AIFF_COMP_ALAW:            u32 = 0x616C6177; // "alaw"
const AIFF_COMP_ALAW_UC:         u32 = 0x414C4157; // "ALAW"
const AIFF_COMP_IN24:            u32 = 0x696E3234; // "in24"
const AIFF_COMP_IN32:            u32 = 0x696E3332; // "in32"
const AIFF_COMP_IMA4:            u32 = 0x696D6134; // "ima4"
const AIFF_IMA4_MAX_PKT_SAMPLES: i64 = ADPCM_QT_IMA4_SAMPLES_PER_PACKET * ADPCM_MAX_CHANNELS;

const PCM_INV_I8:      f32 = 1.0 / 128.0;
const PCM_INV_I16:     f32 = 1.0 / 32768.0;
const PCM_INV_I24:     f32 = 1.0 / 8388608.0;
const PCM_INV_I32_F64: f64 = 1.0 / 2147483648.0;

// ITU-T G.711 mu-law to signed 16-bit PCM lookup table.
const PCM_ULAW_LUT: i16[256] = [
    -32124, -31100, -30076, -29052, -28028, -27004, -25980, -24956,
    -23932, -22908, -21884, -20860, -19836, -18812, -17788, -16764,
    -15996, -15484, -14972, -14460, -13948, -13436, -12924, -12412,
    -11900, -11388, -10876, -10364, -9852, -9340, -8828, -8316,
    -7932, -7676, -7420, -7164, -6908, -6652, -6396, -6140,
    -5884, -5628, -5372, -5116, -4860, -4604, -4348, -4092,
    -3900, -3772, -3644, -3516, -3388, -3260, -3132, -3004,
    -2876, -2748, -2620, -2492, -2364, -2236, -2108, -1980,
    -1884, -1820, -1756, -1692, -1628, -1564, -1500, -1436,
    -1372, -1308, -1244, -1180, -1116, -1052, -988, -924,
    -876, -844, -812, -780, -748, -716, -684, -652,
    -620, -588, -556, -524, -492, -460, -428, -396,
    -372, -356, -340, -324, -308, -292, -276, -260,
    -244, -228, -212, -196, -180, -164, -148, -132,
    -120, -112, -104, -96, -88, -80, -72, -64,
    -56, -48, -40, -32, -24, -16, -8, 0,
    32124, 31100, 30076, 29052, 28028, 27004, 25980, 24956,
    23932, 22908, 21884, 20860, 19836, 18812, 17788, 16764,
    15996, 15484, 14972, 14460, 13948, 13436, 12924, 12412,
    11900, 11388, 10876, 10364, 9852, 9340, 8828, 8316,
    7932, 7676, 7420, 7164, 6908, 6652, 6396, 6140,
    5884, 5628, 5372, 5116, 4860, 4604, 4348, 4092,
    3900, 3772, 3644, 3516, 3388, 3260, 3132, 3004,
    2876, 2748, 2620, 2492, 2364, 2236, 2108, 1980,
    1884, 1820, 1756, 1692, 1628, 1564, 1500, 1436,
    1372, 1308, 1244, 1180, 1116, 1052, 988, 924,
    876, 844, 812, 780, 748, 716, 684, 652,
    620, 588, 556, 524, 492, 460, 428, 396,
    372, 356, 340, 324, 308, 292, 276, 260,
    244, 228, 212, 196, 180, 164, 148, 132,
    120, 112, 104, 96, 88, 80, 72, 64,
    56, 48, 40, 32, 24, 16, 8, 0,
];

// ITU-T G.711 A-law to signed 16-bit PCM lookup table.
const PCM_ALAW_LUT: i16[256] = [
    -5504, -5248, -6016, -5760, -4480, -4224, -4992, -4736,
    -7552, -7296, -8064, -7808, -6528, -6272, -7040, -6784,
    -2752, -2624, -3008, -2880, -2240, -2112, -2496, -2368,
    -3776, -3648, -4032, -3904, -3264, -3136, -3520, -3392,
    -22016, -20992, -24064, -23040, -17920, -16896, -19968, -18944,
    -30208, -29184, -32256, -31232, -26112, -25088, -28160, -27136,
    -11008, -10496, -12032, -11520, -8960, -8448, -9984, -9472,
    -15104, -14592, -16128, -15616, -13056, -12544, -14080, -13568,
    -344, -328, -376, -360, -280, -264, -312, -296,
    -472, -456, -504, -488, -408, -392, -440, -424,
    -88, -72, -120, -104, -24, -8, -56, -40,
    -216, -200, -248, -232, -152, -136, -184, -168,
    -1376, -1312, -1504, -1440, -1120, -1056, -1248, -1184,
    -1888, -1824, -2016, -1952, -1632, -1568, -1760, -1696,
    -688, -656, -752, -720, -560, -528, -624, -592,
    -944, -912, -1008, -976, -816, -784, -880, -848,
    5504, 5248, 6016, 5760, 4480, 4224, 4992, 4736,
    7552, 7296, 8064, 7808, 6528, 6272, 7040, 6784,
    2752, 2624, 3008, 2880, 2240, 2112, 2496, 2368,
    3776, 3648, 4032, 3904, 3264, 3136, 3520, 3392,
    22016, 20992, 24064, 23040, 17920, 16896, 19968, 18944,
    30208, 29184, 32256, 31232, 26112, 25088, 28160, 27136,
    11008, 10496, 12032, 11520, 8960, 8448, 9984, 9472,
    15104, 14592, 16128, 15616, 13056, 12544, 14080, 13568,
    344, 328, 376, 360, 280, 264, 312, 296,
    472, 456, 504, 488, 408, 392, 440, 424,
    88, 72, 120, 104, 24, 8, 56, 40,
    216, 200, 248, 232, 152, 136, 184, 168,
    1376, 1312, 1504, 1440, 1120, 1056, 1248, 1184,
    1888, 1824, 2016, 1952, 1632, 1568, 1760, 1696,
    688, 656, 752, 720, 560, 528, 624, 592,
    944, 912, 1008, 976, 816, 784, 880, 848,
];

// Returns packed byte width per sample for `enc` (`0` for `Unknown`).
inline fn bytes_per_sample(enc: PcmSampleEncoding) -> i64 {
    match enc {
        PcmI8, PcmU8, G711Ulaw, G711Alaw => { return 1; },
        PcmI16Le, PcmI16Be => { return 2; },
        PcmI24Le, PcmI24Be => { return 3; },
        PcmI32Le, PcmI32Be, Float32Le, Float32Be => { return 4; },
        Float64Le, Float64Be => { return 8; },
        Unknown => { return 0; },
    }
}

inline fn pcm_f32_from_bits(bits: u32) -> f32 {
    if (bits & 0x7F800000) == 0x7F800000 {
        return 0.0;
    }
    return binary::f32_of_bits(bits);
}

inline fn pcm_f32_from_f64_bits(lo: u32, hi: u32) -> f32 {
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

checkfree fn pcm_decode_i8(src: const u8[:], out: f32[:], count: i64) {
    guard count >= 0 && count <= out.len && count <= src.len else { return; }
    for i in 0..count {
        let s:  i8  = src[i] as! i8;
        let si: i32 = s;
        out[i] = si * PCM_INV_I8;
    }
}

checkfree fn pcm_decode_u8(src: const u8[:], out: f32[:], count: i64) {
    guard count >= 0 && count <= out.len && count <= src.len else { return; }
    for i in 0..count {
        let b: i32 = src[i];
        out[i] = (b - 128) * PCM_INV_I8;
    }
}

checkfree fn pcm_decode_16(src: const u8[:], out: f32[:], count: i64, big_endian: bool) {
    guard count >= 0 && count <= out.len && count <= src.len / 2 else { return; }
    for i in 0..count {
        let p = i * 2;
        guard p >= 0 && p < src.len && p + 1 < src.len else { return; }
        let b0:  u16 = src[p];
        let b1:  u16 = src[p + 1];
        let raw: u16 = if big_endian { (b0 << 8) | b1 } else { b0 | (b1 << 8) };
        let s:   i16 = raw as! i16;
        out[i] = s * PCM_INV_I16;
    }
}

checkfree fn pcm_decode_24(src: const u8[:], out: f32[:], count: i64, big_endian: bool) {
    guard count >= 0 && count <= out.len && count <= src.len / 3 else { return; }
    for i in 0..count {
        let p = i * 3;
        guard p >= 0 && p < src.len && p + 2 < src.len else { return; }
        let b0:      u32 = src[p];
        let b1:      u32 = src[p + 1];
        let b2:      u32 = src[p + 2];
        let raw_u32: u32 = if big_endian { (b0 << 16) | (b1 << 8) | b2 } else { b0 | (b1 << 8) | (b2 << 16) };
        let raw_i64: i64 = raw_u32;
        let s:       i64 = if (raw_u32 & 0x800000) != 0 { raw_i64 - 0x1000000 } else { raw_i64 };
        out[i] = s * PCM_INV_I24;
    }
}

inline fn pcm_read_u32(src: const u8[:], p: i64, big_endian: bool) -> u32 {
    guard p >= 0 && p < src.len && p + 3 < src.len else { return 0; }
    let b0: u32 = src[p];
    let b1: u32 = src[p + 1];
    let b2: u32 = src[p + 2];
    let b3: u32 = src[p + 3];
    if big_endian {
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
    }
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

checkfree fn pcm_decode_i32(src: const u8[:], out: f32[:], count: i64, big_endian: bool) {
    guard count >= 0 && count <= out.len && count <= src.len / 4 else { return; }
    for i in 0..count {
        let s: i32 = pcm_read_u32(src, i * 4, big_endian) as! i32;
        out[i] = (s * PCM_INV_I32_F64) as f32;
    }
}

checkfree fn pcm_decode_f32(src: const u8[:], out: f32[:], count: i64, big_endian: bool) {
    guard count >= 0 && count <= out.len && count <= src.len / 4 else { return; }
    for i in 0..count {
        out[i] = pcm_f32_from_bits(pcm_read_u32(src, i * 4, big_endian));
    }
}

checkfree fn pcm_decode_f64(src: const u8[:], out: f32[:], count: i64, big_endian: bool) {
    guard count >= 0 && count <= out.len && count <= src.len / 8 else { return; }
    for i in 0..count {
        let p = i * 8;
        guard p >= 0 && p < src.len && p + 7 < src.len else { return; }
        let b0: u32 = src[p];
        let b1: u32 = src[p + 1];
        let b2: u32 = src[p + 2];
        let b3: u32 = src[p + 3];
        let b4: u32 = src[p + 4];
        let b5: u32 = src[p + 5];
        let b6: u32 = src[p + 6];
        let b7: u32 = src[p + 7];
        var lo: u32 = 0;
        var hi: u32 = 0;
        if big_endian {
            hi = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
            lo = (b4 << 24) | (b5 << 16) | (b6 << 8) | b7;
        } else {
            lo = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
            hi = b4 | (b5 << 8) | (b6 << 16) | (b7 << 24);
        }
        out[i] = pcm_f32_from_f64_bits(lo, hi);
    }
}

checkfree fn pcm_decode_g711(src: const u8[:], out: f32[:], count: i64, is_alaw: bool) {
    guard count >= 0 && count <= out.len && count <= src.len else { return; }
    for i in 0..count {
        let idx = src[i];
        let s: i32 = if is_alaw { PCM_ALAW_LUT[idx] } else { PCM_ULAW_LUT[idx] };
        out[i] = s * PCM_INV_I16;
    }
}

// Decodes `sample_count` packed PCM or G.711 samples from `src` into normalized `f32` samples in `out`.
// Supports 8-bit signed/unsigned, 16/24/32-bit LE/BE integer PCM, IEEE f32/f64 LE/BE, and G.711 ulaw/alaw.
// Sanitizes non-finite IEEE float inputs to `0.0`.
//
// Example:
//   let err = kometa_codec::pcm_decode_samples_f32(kometa_codec::PcmSampleEncoding.PcmI16Be, src, out, 512);
fn pcm_decode_samples_f32(
    encoding:     PcmSampleEncoding,
    src:          const u8[:],
    out:          f32[:],
    sample_count: i64,
) -> CodecError {
    guard sample_count >= 0 else { return CodecError.InvalidHeader; }
    let bps = encoding.bytes_per_sample();
    guard bps > 0 else { return CodecError.UnsupportedFormat; }
    if sample_count == 0 {
        return CodecError.None;
    }
    guard sample_count <= out.len else { return CodecError.OutputBufferTooSmall; }
    guard sample_count <= src.len / bps else { return CodecError.NeedMoreInput; }

    match encoding {
        PcmI8 => { pcm_decode_i8(src, out, sample_count); },
        PcmU8 => { pcm_decode_u8(src, out, sample_count); },
        PcmI16Le => { pcm_decode_16(src, out, sample_count, false); },
        PcmI16Be => { pcm_decode_16(src, out, sample_count, true); },
        PcmI24Le => { pcm_decode_24(src, out, sample_count, false); },
        PcmI24Be => { pcm_decode_24(src, out, sample_count, true); },
        PcmI32Le => { pcm_decode_i32(src, out, sample_count, false); },
        PcmI32Be => { pcm_decode_i32(src, out, sample_count, true); },
        Float32Le => { pcm_decode_f32(src, out, sample_count, false); },
        Float32Be => { pcm_decode_f32(src, out, sample_count, true); },
        Float64Le => { pcm_decode_f64(src, out, sample_count, false); },
        Float64Be => { pcm_decode_f64(src, out, sample_count, true); },
        G711Ulaw => { pcm_decode_g711(src, out, sample_count, false); },
        G711Alaw => { pcm_decode_g711(src, out, sample_count, true); },
        Unknown => { return CodecError.UnsupportedFormat; },
    }
    return CodecError.None;
}

// Parsed AIFF / AIFF-C stream metadata and sound-data chunk layout.
struct AiffHeader {
    is_aifc:         bool              = false,
    is_ima4:         bool              = false,
    fver_timestamp:  u32               = 0,
    compression:     u32               = AIFF_COMP_NONE,
    encoding:        PcmSampleEncoding = PcmSampleEncoding.Unknown,
    sample_rate:     u32               = 0,
    channels:        u8                = 0,
    bits_per_sample: u8                = 0,
    block_align:     u16               = 0,
    total_frames:    u64               = 0,
    ssnd_offset:     u32               = 0,
    ssnd_block_size: u32               = 0,
    data_offset:     i64               = 0,
    data_size:       u64               = 0,
}

// Streaming AIFF / AIFF-C decoder tracking byte progress through the `"SSND"` payload.
struct AiffDecoder {
    header:       AiffHeader                     = AiffHeader { .. },
    bytes_read:   u64                            = 0,
    initialized:  bool                           = false,
    ima4_state:   AdpcmImaQtState                = AdpcmImaQtState { .. },
    ima4_pkt_buf: f32[AIFF_IMA4_MAX_PKT_SAMPLES] = [0.0; AIFF_IMA4_MAX_PKT_SAMPLES],
    ima4_pkt_pos: u8                             = 0,
    ima4_pkt_len: u8                             = 0,
}

inline fn aiff_match_fourcc(src: const u8[:], off: i64, c0: u8, c1: u8, c2: u8, c3: u8) -> bool {
    guard off >= 0 && off <= src.len - 4 else { return false; }
    return src[off] == c0 && src[off + 1] == c1 && src[off + 2] == c2 && src[off + 3] == c3;
}

// Decodes a 10-byte big-endian IEEE-754 extended float (80-bit) sample rate into rounded `u32`.
// Returns `(0, false)` on negative, zero, subnormal, Inf/NaN, or out-of-range exponents.
//
// Example:
//   // 44100 Hz = [0x40, 0x0E, 0xAC, 0x44, 0, 0, 0, 0, 0, 0]
//   let sr, ok = kometa_codec::aiff_decode_f80_u32(bytes10);
fn aiff_decode_f80_u32(src: const u8[:]) -> u32, bool {
    guard src.len >= 10 else { return 0, false; }
    let exp_raw: u16 = codec_read_be_u16(src, 0);
    if (exp_raw & 0x8000) != 0 {
        return 0, false;
    }
    let exp_biased: i32 = exp_raw & 0x7FFF;
    if exp_biased == 0 || exp_biased == 0x7FFF {
        return 0, false;
    }
    let m_hi:     u64 = codec_read_be_u32(src, 2);
    let m_lo:     u64 = codec_read_be_u32(src, 6);
    let mantissa: u64 = (m_hi << 32) | m_lo;
    if (mantissa & 0x8000_0000_0000_0000) == 0 {
        return 0, false;
    }
    let e: i32 = exp_biased - 16383;
    if e < 0 || e > 20 {
        return 0, false;
    }
    let shift: u64 = (63 - e) as u64;
    let half:  u64 = (1 as u64) << (shift - 1);
    let val: u64 = if mantissa <= 0xFFFF_FFFF_FFFF_FFFF - half {
        (mantissa + half) >> shift
    } else {
        (1 as u64) << ((e + 1) as u64)
    };
    if val == 0 || val > AIFF_MAX_SAMPLE_RATE {
        return 0, false;
    }
    return val as! u32, true;
}

// Maps an AIFF/AIFC `(is_aifc, comp_fourcc, sample_size)` tuple to `(PcmSampleEncoding, eff_bits, err)`.
fn aiff_resolve_encoding(is_aifc: bool, comp: u32, sample_size: u16) -> PcmSampleEncoding, u8, CodecError {
    if !is_aifc || comp == AIFF_COMP_NONE || comp == AIFF_COMP_TWOS {
        if sample_size == 8 { return PcmSampleEncoding.PcmI8, 8, CodecError.None; }
        if sample_size == 16 { return PcmSampleEncoding.PcmI16Be, 16, CodecError.None; }
        if sample_size == 24 { return PcmSampleEncoding.PcmI24Be, 24, CodecError.None; }
        if sample_size == 32 { return PcmSampleEncoding.PcmI32Be, 32, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    if comp == AIFF_COMP_SOWT {
        if sample_size == 8 { return PcmSampleEncoding.PcmI8, 8, CodecError.None; }
        if sample_size == 16 { return PcmSampleEncoding.PcmI16Le, 16, CodecError.None; }
        if sample_size == 24 { return PcmSampleEncoding.PcmI24Le, 24, CodecError.None; }
        if sample_size == 32 { return PcmSampleEncoding.PcmI32Le, 32, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    if comp == AIFF_COMP_RAW {
        if sample_size == 8 { return PcmSampleEncoding.PcmU8, 8, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    if comp == AIFF_COMP_FL32 || comp == AIFF_COMP_FL32_UC {
        if sample_size == 32 { return PcmSampleEncoding.Float32Be, 32, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    if comp == AIFF_COMP_FL64 || comp == AIFF_COMP_FL64_UC {
        if sample_size == 64 { return PcmSampleEncoding.Float64Be, 64, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    if comp == AIFF_COMP_ULAW || comp == AIFF_COMP_ULAW_UC {
        if sample_size == 8 || sample_size == 16 { return PcmSampleEncoding.G711Ulaw, 16, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    if comp == AIFF_COMP_ALAW || comp == AIFF_COMP_ALAW_UC {
        if sample_size == 8 || sample_size == 16 { return PcmSampleEncoding.G711Alaw, 16, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    if comp == AIFF_COMP_IN24 {
        if sample_size == 24 { return PcmSampleEncoding.PcmI24Be, 24, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    if comp == AIFF_COMP_IN32 {
        if sample_size == 32 { return PcmSampleEncoding.PcmI32Be, 32, CodecError.None; }
        return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedBitDepth;
    }
    return PcmSampleEncoding.Unknown, 0, CodecError.UnsupportedFormat;
}

fn aiff_finalize_frames(hdr: AiffHeader&, comm_frames: u64, raw_ssnd_bytes: u64) {
    let ba_u64: u64 = hdr.block_align;
    if hdr.is_ima4 {
        let ssnd_pkts: u64 = if ba_u64 > 0 { raw_ssnd_bytes / ba_u64 } else { 0 };
        let packets:   u64 = if comm_frames > 0 && comm_frames <= ssnd_pkts { comm_frames } else { ssnd_pkts };
        hdr.data_size = packets * ba_u64;
        hdr.total_frames = packets * (ADPCM_QT_IMA4_SAMPLES_PER_PACKET as u64);
        return;
    }
    if comm_frames > 0 && ba_u64 > 0 && comm_frames <= raw_ssnd_bytes / ba_u64 {
        hdr.data_size = comm_frames * ba_u64;
        hdr.total_frames = comm_frames;
    } else {
        hdr.data_size = raw_ssnd_bytes;
        hdr.total_frames = if ba_u64 > 0 { raw_ssnd_bytes / ba_u64 } else { 0 };
    }
}

fn aiff_parse_comm(src: const u8[:], payload_off: i64, chunk_size_u32: u32, hdr: AiffHeader&) -> u32, CodecError {
    let min_comm = if hdr.is_aifc { AIFC_COMM_MIN_SIZE } else { AIFF_COMM_MIN_SIZE };
    guard chunk_size_u32 >= min_comm else { return 0, CodecError.InvalidHeader; }

    let channels = codec_read_be_u16(src, payload_off);
    let num_frames = codec_read_be_u32(src, payload_off + 2);
    let sample_size = codec_read_be_u16(src, payload_off + 6);
    let sr, sr_ok = aiff_decode_f80_u32(src[payload_off + 8..payload_off + 18]);

    guard channels >= AIFF_MIN_CHANNELS && channels <= AIFF_MAX_CHANNELS else {
        return 0, CodecError.UnsupportedChannelLayout;
    }
    guard sr_ok && sr >= AIFF_MIN_SAMPLE_RATE && sr <= AIFF_MAX_SAMPLE_RATE else {
        return 0, CodecError.UnsupportedSampleRate;
    }

    let comp: u32 = if hdr.is_aifc { codec_read_be_u32(src, payload_off + 18) } else { AIFF_COMP_NONE };
    if hdr.is_aifc && comp == AIFF_COMP_IMA4 {
        guard sample_size == 4 || sample_size == 16 else {
            return 0, CodecError.UnsupportedBitDepth;
        }
        hdr.is_ima4 = true;
        hdr.compression = comp;
        hdr.encoding = PcmSampleEncoding.Unknown;
        hdr.sample_rate = sr;
        hdr.channels = channels as u8;
        hdr.bits_per_sample = 4;
        hdr.block_align = (channels * ADPCM_QT_IMA4_PACKET_BYTES_PER_CH) as u16;
        return num_frames, CodecError.None;
    }

    let enc, eff_bits, enc_err = aiff_resolve_encoding(hdr.is_aifc, comp, sample_size);
    guard enc_err.ok() else { return 0, enc_err; }

    hdr.is_ima4 = false;
    hdr.compression = comp;
    hdr.encoding = enc;
    hdr.sample_rate = sr;
    hdr.channels = channels as u8;
    hdr.bits_per_sample = eff_bits;
    hdr.block_align = (channels * enc.bytes_per_sample()) as u16;
    return num_frames, CodecError.None;
}

fn aiff_parse_ssnd(
    src:            const u8[:],
    form_end:       i64,
    payload_off:    i64,
    chunk_size_u32: u32,
    hdr:            AiffHeader&,
) -> u32, CodecError {
    guard chunk_size_u32 >= AIFF_SSND_HEADER_SIZE else { return 0, CodecError.InvalidHeader; }
    guard AIFF_SSND_HEADER_SIZE <= form_end - payload_off else { return 0, CodecError.NeedMoreInput; }

    let ssnd_off = codec_read_be_u32(src, payload_off);
    let ssnd_blk = codec_read_be_u32(src, payload_off + 4);
    let avail_after_hdr: u32 = chunk_size_u32 - AIFF_SSND_HEADER_SIZE;
    guard ssnd_off <= avail_after_hdr else { return 0, CodecError.InvalidHeader; }
    let audio_off: i64 = payload_off + AIFF_SSND_HEADER_SIZE + ssnd_off;
    guard audio_off <= form_end else { return 0, CodecError.NeedMoreInput; }

    hdr.ssnd_offset = ssnd_off;
    hdr.ssnd_block_size = ssnd_blk;
    hdr.data_offset = audio_off;
    return avail_after_hdr - ssnd_off, CodecError.None;
}

// Parses an AIFF or AIFF-C header through `"FVER"`, `"COMM"`, and `"SSND"` chunks.
// Supports both `"AIFF"` and `"AIFC"` (`NONE`, `twos`, `sowt`, `raw `, `fl32`/`FL32`, `fl64`/`FL64`,
// `ulaw`/`ULAW`, `alaw`/`ALAW`, `in24`, `in32`, `ima4`), 1..8 channels, `SSND` offset/blockSize, and odd-chunk padding.
//
// Example:
//   let hdr, err = kometa_codec::aiff_parse_header(aiff_bytes);
//   if err.ok() {
//       let pcm = aiff_bytes[hdr.data_offset..];
//   }
fn aiff_parse_header(src: const u8[:]) -> AiffHeader, CodecError {
    guard src.len >= AIFF_FORM_HEADER_SIZE else {
        return AiffHeader { .. }, CodecError.NeedMoreInput;
    }
    guard aiff_match_fourcc(src, 0, 'F', 'O', 'R', 'M') else {
        return AiffHeader { .. }, CodecError.InvalidMagic;
    }
    var is_aifc = false;
    if aiff_match_fourcc(src, 8, 'A', 'I', 'F', 'F') {
        is_aifc = false;
    } else if aiff_match_fourcc(src, 8, 'A', 'I', 'F', 'C') {
        is_aifc = true;
    } else {
        return AiffHeader { .. }, CodecError.InvalidMagic;
    }

    let form_size_u32 = codec_read_be_u32(src, 4);
    guard form_size_u32 >= 4 else {
        return AiffHeader { .. }, CodecError.InvalidHeader;
    }
    let form_total: i64 = 8 + (form_size_u32 as i64);
    let form_end:   i64 = if form_total < src.len { form_total } else { src.len };

    var hdr = AiffHeader { is_aifc: is_aifc, .. };
    var have_comm = false;
    var have_ssnd = false;
    var comm_frames:    u32 = 0;
    var raw_ssnd_bytes: u32 = 0;
    var pos:            i64 = AIFF_FORM_HEADER_SIZE;

    while pos < form_end {
        guard form_end - pos >= AIFF_CHUNK_HEADER_SIZE else {
            return AiffHeader { .. }, CodecError.NeedMoreInput;
        }
        let chunk_size_u32 = codec_read_be_u32(src, pos + 4);
        let payload_off: i64 = pos + AIFF_CHUNK_HEADER_SIZE;
        let chunk_size:  i64 = chunk_size_u32;

        if aiff_match_fourcc(src, pos, 'F', 'V', 'E', 'R') {
            guard chunk_size <= form_end - payload_off else { return AiffHeader { .. }, CodecError.NeedMoreInput; }
            guard chunk_size_u32 >= AIFF_FVER_MIN_SIZE else { return AiffHeader { .. }, CodecError.InvalidHeader; }
            hdr.fver_timestamp = codec_read_be_u32(src, payload_off);
        } else if aiff_match_fourcc(src, pos, 'C', 'O', 'M', 'M') {
            guard !have_comm else { return AiffHeader { .. }, CodecError.InvalidHeader; }
            guard chunk_size <= form_end - payload_off else { return AiffHeader { .. }, CodecError.NeedMoreInput; }
            let nf, cerr = aiff_parse_comm(src, payload_off, chunk_size_u32, hdr);
            guard cerr.ok() else { return AiffHeader { .. }, cerr; }
            comm_frames = nf;
            have_comm = true;
            if have_ssnd {
                aiff_finalize_frames(hdr, comm_frames, raw_ssnd_bytes);
                return hdr, CodecError.None;
            }
        } else if aiff_match_fourcc(src, pos, 'S', 'S', 'N', 'D') {
            guard !have_ssnd else { return AiffHeader { .. }, CodecError.InvalidHeader; }
            let rb, serr = aiff_parse_ssnd(src, form_end, payload_off, chunk_size_u32, hdr);
            guard serr.ok() else { return AiffHeader { .. }, serr; }
            raw_ssnd_bytes = rb;
            have_ssnd = true;
            if have_comm {
                aiff_finalize_frames(hdr, comm_frames, raw_ssnd_bytes);
                return hdr, CodecError.None;
            }
        }

        let skip: i64 = chunk_size + (chunk_size & 1);
        guard skip <= form_end - payload_off else {
            return AiffHeader { .. }, CodecError.NeedMoreInput;
        }
        pos = payload_off + skip;
    }

    if src.len < form_total {
        return AiffHeader { .. }, CodecError.NeedMoreInput;
    }
    return AiffHeader { .. }, CodecError.InvalidHeader;
}

// Parses the AIFF/AIFF-C header in `src` and returns an initialized streaming `AiffDecoder`.
//
// Example:
//   var dec, err = kometa_codec::aiff_init(aiff_bytes);
//   assert(err.ok());
fn aiff_init(src: const u8[:]) -> AiffDecoder, CodecError {
    let hdr, err = aiff_parse_header(src);
    guard err.ok() else {
        return AiffDecoder { .. }, err;
    }
    return AiffDecoder {
        header:      hdr,
        bytes_read:  0,
        initialized: true,
        ..
    }, CodecError.None;
}

// Resets streaming read position and QuickTime `ima4` predictor/packet state.
fn flush(dec: AiffDecoder&) {
    dec.bytes_read = 0;
    dec.ima4_state.reset();
    dec.ima4_pkt_pos = 0;
    dec.ima4_pkt_len = 0;
}

// Returns the unified `AudioStreamInfo` contract (leaves `format: AudioFormat.Unknown` for Stage-2).
fn to_audio_info(dec: const AiffDecoder&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.Unknown,
        sample_rate:     dec.header.sample_rate,
        channels:        dec.header.channels,
        bits_per_sample: dec.header.bits_per_sample,
        total_frames:    dec.header.total_frames,
    };
}

fn aiff_decode_ima4(dec: AiffDecoder&, pcm_bytes: const u8[:], out_f32: f32[:]) -> DecodeResult {
    let ch: i64 = dec.header.channels;
    guard ch >= 1 && ch <= AIFF_MAX_CHANNELS && dec.header.block_align == ch * ADPCM_QT_IMA4_PACKET_BYTES_PER_CH else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    let out_cap_frames: i64 = out_f32.len / ch;
    guard out_cap_frames > 0 else {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.OutputBufferTooSmall };
    }
    if dec.bytes_read >= dec.header.data_size && dec.ima4_pkt_pos >= dec.ima4_pkt_len {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }

    let pkt_bytes:     i64 = dec.header.block_align;
    let pkt_bytes_u64: u64 = dec.header.block_align;
    var frames_written: i64 = 0;
    var bytes_consumed: i64 = 0;
    var src_off:        i64 = 0;

    while frames_written < out_cap_frames {
        if dec.ima4_pkt_pos < dec.ima4_pkt_len {
            let avail_pkt: i64 = (dec.ima4_pkt_len as i64) - dec.ima4_pkt_pos;
            let need_frames = out_cap_frames - frames_written;
            let take = if avail_pkt < need_frames { avail_pkt } else { need_frames };
            let src_s = dec.ima4_pkt_pos * ch;
            let dst_s = frames_written * ch;
            let copy_s = take * ch;
            for i in 0..copy_s {
                out_f32[dst_s + i] = dec.ima4_pkt_buf[src_s + i];
            }
            dec.ima4_pkt_pos = (dec.ima4_pkt_pos + take) as! u8;
            if dec.ima4_pkt_pos >= dec.ima4_pkt_len {
                dec.ima4_pkt_pos = 0;
                dec.ima4_pkt_len = 0;
            }
            frames_written += take;
            continue;
        }

        let rem_data_u64: u64 = if dec.header.data_size > dec.bytes_read {
            dec.header.data_size - dec.bytes_read
        } else {
            0
        };
        if rem_data_u64 < pkt_bytes_u64 {
            break;
        }
        if pcm_bytes.len - src_off < pkt_bytes {
            if frames_written > 0 || bytes_consumed > 0 {
                break;
            }
            return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.NeedMoreInput };
        }

        let rem_out_frames = out_cap_frames - frames_written;
        let pkt_slice = pcm_bytes[src_off..src_off + pkt_bytes];
        if rem_out_frames >= ADPCM_QT_IMA4_SAMPLES_PER_PACKET {
            let nf, perr = adpcm_ima_qt_decode_packet(dec.ima4_state, pkt_slice, ch, out_f32[frames_written * ch..]);
            guard perr.ok() else {
                if frames_written > 0 || bytes_consumed > 0 { break; }
                return DecodeResult { bytes_consumed: 0, frames_written: 0, err: perr };
            }
            frames_written += nf;
        } else {
            let nf, perr = adpcm_ima_qt_decode_packet(dec.ima4_state, pkt_slice, ch, dec.ima4_pkt_buf[..]);
            guard perr.ok() else {
                if frames_written > 0 || bytes_consumed > 0 { break; }
                return DecodeResult { bytes_consumed: 0, frames_written: 0, err: perr };
            }
            dec.ima4_pkt_pos = 0;
            dec.ima4_pkt_len = nf as! u8;
        }
        src_off += pkt_bytes;
        bytes_consumed += pkt_bytes;
        dec.bytes_read += pkt_bytes_u64;
    }

    return DecodeResult {
        bytes_consumed: bytes_consumed,
        frames_written: frames_written,
        err:            CodecError.None,
    };
}

// Decodes complete whole frames from `pcm_bytes` into interleaved normalized `f32` samples in `out_f32`.
// Respects `header.data_size - bytes_read`, avoids consuming partial frames, supports AIFF-C `ima4`,
// and sanitizes NaN/Inf floats.
//
// Example:
//   let res = dec.decode_pcm(aiff_bytes[dec.header.data_offset..], out_buf);
fn decode_pcm(dec: AiffDecoder&, pcm_bytes: const u8[:], out_f32: f32[:]) -> DecodeResult {
    guard dec.initialized && dec.header.block_align > 0 && dec.header.channels > 0 else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    if dec.header.is_ima4 {
        return aiff_decode_ima4(dec, pcm_bytes, out_f32);
    }
    if dec.bytes_read >= dec.header.data_size {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }

    let rem_data_u64:    u64 = dec.header.data_size - dec.bytes_read;
    let block_align_i64: i64 = dec.header.block_align;
    let block_align_u64: u64 = dec.header.block_align;
    let channels_i64:    i64 = dec.header.channels;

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
    let dec_err = pcm_decode_samples_f32(
        dec.header.encoding,
        pcm_bytes[0..bytes_to_consume],
        out_f32[0..sample_count],
        sample_count,
    );
    guard dec_err.ok() else {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: dec_err };
    }

    dec.bytes_read += bytes_to_consume as u64;
    return DecodeResult {
        bytes_consumed: bytes_to_consume,
        frames_written: frames_to_decode,
        err:            CodecError.None,
    };
}

// Seeks to `target_frame` (clamped to `header.total_frames`, packet-aligned for `ima4`) in O(1) time.
// Updates `dec.bytes_read`, resets `ima4` predictor state, and returns `(actual_frame, data_byte_offset, err)`.
//
// Example:
//   let frame, data_off, err = aiff_dec.seek_to_frame(4410);
fn seek_to_frame(dec: AiffDecoder&, target_frame: u64) -> u64, i64, CodecError {
    guard dec.initialized && dec.header.block_align > 0 else {
        return 0, 0, CodecError.InvalidHeader;
    }
    dec.ima4_state.reset();
    dec.ima4_pkt_pos = 0;
    dec.ima4_pkt_len = 0;

    let total = dec.header.total_frames;
    let clamped = if target_frame > total { total } else { target_frame };
    let align_u64: u64 = dec.header.block_align;

    if dec.header.is_ima4 {
        let spb:      u64 = ADPCM_QT_IMA4_SAMPLES_PER_PACKET as u64;
        let pkt_idx:  u64 = clamped / spb;
        let actual:   u64 = pkt_idx * spb;
        let max_pkts: u64 = 0x7FFF_FFFF_FFFF_FFFF / align_u64;
        guard pkt_idx <= max_pkts else {
            return 0, 0, CodecError.InvalidHeader;
        }
        let byte_off_u64: u64 = pkt_idx * align_u64;
        guard byte_off_u64 <= dec.header.data_size else {
            return 0, 0, CodecError.InvalidHeader;
        }
        dec.bytes_read = byte_off_u64;
        return actual, byte_off_u64 as! i64, CodecError.None;
    }

    let max_frames: u64 = 0x7FFF_FFFF_FFFF_FFFF / align_u64;
    guard clamped <= max_frames else {
        return 0, 0, CodecError.InvalidHeader;
    }
    let byte_off_u64: u64 = clamped * align_u64;
    guard byte_off_u64 <= dec.header.data_size else {
        return 0, 0, CodecError.InvalidHeader;
    }
    dec.bytes_read = byte_off_u64;
    return clamped, byte_off_u64 as! i64, CodecError.None;
}
