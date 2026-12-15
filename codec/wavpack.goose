// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose WavPack v4/v5 (.wv) audio decoder (8/16/24/32-bit PCM, IEEE float32, hybrid, 1..8 ch).
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero libm, UFCS method API.
namespace kometa_codec;

import std;
import binary;
import .types;

const WV_MAGIC_0: u8 = 'w';
const WV_MAGIC_1: u8 = 'v';
const WV_MAGIC_2: u8 = 'p';
const WV_MAGIC_3: u8 = 'k';

const WV_HEADER_BYTES:      i64 = 32;
const WV_MIN_CK_SIZE:       u32 = 24;
const WV_MAX_CK_SIZE:       u32 = 16777216;
const WV_VERSION_MIN:       u16 = 0x0402;
const WV_VERSION_MAX:       u16 = 0x0410;
const WV_MAX_CHANNELS:      i64 = 8;
const WV_MAX_BLOCKS_PER_FR: i64 = 4;
const WV_MAX_DECORR_PASSES: i64 = 16;
const WV_BATCH_FRAMES:      i64 = 256;

// WavPack block header flags (32-bit bitmask).
const WV_FLAG_BYTES_MASK:     u32 = 0x00000003;
const WV_FLAG_MONO:           u32 = 0x00000004;
const WV_FLAG_HYBRID:         u32 = 0x00000008;
const WV_FLAG_JOINT_STEREO:   u32 = 0x00000010;
const WV_FLAG_CROSS_DECORR:   u32 = 0x00000020;
const WV_FLAG_HYBRID_SHAPE:   u32 = 0x00000040;
const WV_FLAG_FLOAT_DATA:     u32 = 0x00000080;
const WV_FLAG_INT32_DATA:     u32 = 0x00000100;
const WV_FLAG_HYBRID_BITRATE: u32 = 0x00000200;
const WV_FLAG_HYBRID_BALANCE: u32 = 0x00000400;
const WV_FLAG_INITIAL_BLOCK:  u32 = 0x00000800;
const WV_FLAG_FINAL_BLOCK:    u32 = 0x00001000;
const WV_FLAG_FALSE_STEREO:   u32 = 0x08000000;
const WV_FLAG_HAS_CHECKSUM:   u32 = 0x20000000;
const WV_FLAG_DSD_DATA:       u32 = 0x40000000;

// WavPack metadata sub-block IDs (lower 6 bits of sub-block tag byte).
const WV_ID_DUMMY:          u8 = 0x00;
const WV_ID_ENCODER_INFO:   u8 = 0x01;
const WV_ID_DECORR_TERMS:   u8 = 0x02;
const WV_ID_DECORR_WEIGHTS: u8 = 0x03;
const WV_ID_DECORR_SAMPLES: u8 = 0x04;
const WV_ID_ENTROPY_VARS:   u8 = 0x05;
const WV_ID_HYBRID_PROFILE: u8 = 0x06;
const WV_ID_SHAPING_WT:     u8 = 0x07;
const WV_ID_FLOAT_INFO:     u8 = 0x08;
const WV_ID_INT32_INFO:     u8 = 0x09;
const WV_ID_WV_BITSTREAM:   u8 = 0x0A;
const WV_ID_WVC_BITSTREAM:  u8 = 0x0B;
const WV_ID_WVX_BITSTREAM:  u8 = 0x0C;
const WV_ID_CHANNEL_INFO:   u8 = 0x0D;
const WV_ID_DSD_BLOCK:      u8 = 0x0E;
const WV_ID_SAMPLE_RATE:    u8 = 0x27;
const WV_ID_OPTIONAL_MASK:  u8 = 0x20;

// Float reconstruction flags from `ID_FLOAT_INFO` byte 0.
const WV_FLT_SHIFT_ONES: u8 = 0x01;
const WV_FLT_SHIFT_SAME: u8 = 0x02;
const WV_FLT_SHIFT_SENT: u8 = 0x04;
const WV_FLT_ZEROS_SENT: u8 = 0x08;
const WV_FLT_NEG_ZEROS:  u8 = 0x10;
const WV_FLT_EXCEPTIONS: u8 = 0x20;

// Standard 4-bit sample rate index table (`sr_code` 0..14; 15 = custom `ID_SAMPLE_RATE`).
const WV_SAMPLE_RATES: u32[15] = [
    6000, 8000, 9600, 11025, 12000, 16000, 22050, 24000,
    32000, 44100, 48000, 64000, 88200, 96000, 192000,
];

// WavPack 8-bit base-2 exponential lookup table for restoring decorrelation samples and medians.
const WV_EXP2_LUT: u8[256] = [
    0x00, 0x01, 0x01, 0x02, 0x03, 0x03, 0x04, 0x05, 0x06, 0x06, 0x07, 0x08, 0x08, 0x09, 0x0A, 0x0B,
    0x0B, 0x0C, 0x0D, 0x0E, 0x0E, 0x0F, 0x10, 0x10, 0x11, 0x12, 0x13, 0x13, 0x14, 0x15, 0x16, 0x16,
    0x17, 0x18, 0x19, 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1D, 0x1E, 0x1F, 0x20, 0x20, 0x21, 0x22, 0x23,
    0x24, 0x24, 0x25, 0x26, 0x27, 0x28, 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2C, 0x2D, 0x2E, 0x2F, 0x30,
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x3A, 0x3B, 0x3C, 0x3D,
    0x3E, 0x3F, 0x40, 0x41, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x48, 0x49, 0x4A, 0x4B,
    0x4C, 0x4D, 0x4E, 0x4F, 0x50, 0x51, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A,
    0x5B, 0x5C, 0x5D, 0x5E, 0x5E, 0x5F, 0x60, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
    0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x6F, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79,
    0x7A, 0x7B, 0x7C, 0x7D, 0x7E, 0x7F, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x87, 0x88, 0x89, 0x8A,
    0x8B, 0x8C, 0x8D, 0x8E, 0x8F, 0x90, 0x91, 0x92, 0x93, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0x9B,
    0x9C, 0x9D, 0x9F, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD,
    0xAF, 0xB0, 0xB1, 0xB2, 0xB3, 0xB4, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0,
    0xC2, 0xC3, 0xC4, 0xC5, 0xC6, 0xC8, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF, 0xD0, 0xD2, 0xD3, 0xD4,
    0xD6, 0xD7, 0xD8, 0xD9, 0xDB, 0xDC, 0xDD, 0xDE, 0xE0, 0xE1, 0xE2, 0xE4, 0xE5, 0xE6, 0xE8, 0xE9,
    0xEA, 0xEC, 0xED, 0xEE, 0xF0, 0xF1, 0xF2, 0xF4, 0xF5, 0xF6, 0xF8, 0xF9, 0xFA, 0xFC, 0xFD, 0xFF,
];

// Parsed 32-byte WavPack block header.
struct WvBlockHeader {
    block_bytes:     i64  = 0,
    version:         u16  = 0,
    total_samples:   u64  = 0,
    unknown_length:  bool = false,
    block_index:     u64  = 0,
    block_samples:   u32  = 0,
    flags:           u32  = 0,
    crc:             u32  = 0,
    bytes_per_samp:  u8   = 2,
    block_channels:  u8   = 2,
    coded_channels:  u8   = 2,
    sample_rate:     u32  = 0,
    is_initial:      bool = true,
    is_final:        bool = true,
    is_float:        bool = false,
    is_int32:        bool = false,
    is_hybrid:       bool = false,
    is_joint_stereo: bool = false,
    is_false_stereo: bool = false,
    shift:           u8   = 0,
}

// LSB-first 64-bit bitstream reader for WavPack entropy (`ID_WV_BITSTREAM`) and extra (`ID_WVX_BITSTREAM`) payloads.
struct WvLeBitReader {
    byte_pos:  i64 = 0,
    end_pos:   i64 = 0,
    bit_buf:   u64 = 0,
    bit_count: i32 = 0,
}

// Refills `r.bit_buf` LSB-first up to 64 bits within `[byte_pos, end_pos)`.
checkfree fn refill(r: WvLeBitReader&, src: const u8[:]) {
    let lim = min(r.end_pos, src.len);
    var pos = r.byte_pos;
    guard pos >= 0 && pos < lim && lim <= src.len else { return; }
    guard r.bit_count >= 0 && r.bit_count <= 64 else { return; }
    if r.bit_count <= 32 && pos + 3 < lim {
        let w: u64 = ((src[pos + 3] as u64) << 24) |
            ((src[pos + 2] as u64) << 16) |
            ((src[pos + 1] as u64) << 8) |
            src[pos];
        r.bit_buf |= w << (r.bit_count as! u64);
        r.bit_count += 32;
        pos += 4;
    }
    if r.bit_count <= 32 && pos + 3 < lim {
        let w: u64 = ((src[pos + 3] as u64) << 24) |
            ((src[pos + 2] as u64) << 16) |
            ((src[pos + 1] as u64) << 8) |
            src[pos];
        r.bit_buf |= w << (r.bit_count as! u64);
        r.bit_count += 32;
        pos += 4;
    }
    while r.bit_count <= 56 && pos < lim {
        r.bit_buf |= (src[pos] as u64) << (r.bit_count as! u64);
        r.bit_count += 8;
        pos += 1;
    }
    r.byte_pos = pos;
}

// Reads `n` bits (`0 <= n <= 32`) LSB-first, returning `(val, ok)`. Zero-pads beyond `end_pos` only when `pad_eof` is false? No: fails closed on underflow when `strict` or zero-pads cleanly.
fn read_u32(r: WvLeBitReader&, src: const u8[:], n: i32) -> u32, bool {
    guard n >= 0 && n <= 32 else { return 0, false; }
    if n == 0 {
        return 0, true;
    }
    if r.bit_count < n {
        r.refill(src);
    }
    guard r.bit_count >= n else { return 0, false; }
    let mask: u64 = if n == 32 { 0xFFFF_FFFF } else { ((1 as u64) << (n as! u64)) - 1 };
    let val = (r.bit_buf & mask) as! u32;
    r.bit_buf >>= (n as! u64);
    r.bit_count -= n;
    return val, true;
}

// Reads a single bit LSB-first (`0` or `1`), returning `-1` on underflow.
inline fn read_bit(r: WvLeBitReader&, src: const u8[:]) -> i32 {
    if r.bit_count == 0 {
        r.refill(src);
        guard r.bit_count > 0 else { return -1; }
    }
    let val = (r.bit_buf & 1) as! i32;
    r.bit_buf >>= 1;
    r.bit_count -= 1;
    return val;
}

// Counts consecutive `1` bits terminated by a `0` bit using hardware `ctz(~r.bit_buf)`.
fn read_unary_ones(r: WvLeBitReader&, src: const u8[:]) -> u32, bool {
    var ones: u32 = 0;
    loop {
        if r.bit_count == 0 {
            r.refill(src);
            guard r.bit_count > 0 else { return 0, false; }
        }
        let inv = ~r.bit_buf;
        if inv != 0 {
            let tz = ctz(inv) as! i32;
            if tz < r.bit_count {
                let total = ones + (tz as! u32);
                guard total <= 65536 else { return 0, false; }
                let drop = tz + 1;
                if drop >= 64 {
                    r.bit_buf = 0;
                    r.bit_count = 0;
                } else {
                    r.bit_buf >>= (drop as! u64);
                    r.bit_count -= drop;
                }
                return total, true;
            }
        }
        let avail = r.bit_count as! u32;
        guard ones <= 65536 && avail <= 65536 - ones else { return 0, false; }
        ones += avail;
        r.bit_buf = 0;
        r.bit_count = 0;
    }
}

// Restores a signed 16-bit WavPack log2 representation (`exp2s`) into linear `i32`.
inline fn wv_exp2_i16(val: i16) -> i32 {
    if val < 0 {
        let neg: i32 = -(val as i32);
        let exp: i32 = neg >> 8;
        if exp >= 41 { return 0; }
        let mant: u32 = (WV_EXP2_LUT[neg & 0xFF] as u32) | 0x100;
        let mag:  u32 = if exp > 9 { mant << ((exp - 9) as! u32) } else { mant >> ((9 - exp) as! u32) };
        return (0 - mag) as! i32;
    }
    let pos: i32 = val;
    let exp: i32 = pos >> 8;
    if exp >= 41 { return 0; }
    let mant: u32 = (WV_EXP2_LUT[pos & 0xFF] as u32) | 0x100;
    let mag:  u32 = if exp > 9 { mant << ((exp - 9) as! u32) } else { mant >> ((9 - exp) as! u32) };
    return mag as! i32;
}

// Restores an unsigned 16-bit WavPack log2 median (`exp2s`) into `u32`.
inline fn wv_exp2_u16(val: u16) -> u32 {
    let v:   u32 = val;
    let exp: i32 = (v >> 8) as! i32;
    if exp >= 41 { return 0; }
    let mant: u32 = (WV_EXP2_LUT[v & 0xFF] as u32) | 0x100;
    return if exp > 9 { mant << ((exp - 9) as! u32) } else { mant >> ((9 - exp) as! u32) };
}

// Restores an 8-bit signed decorrelation weight into Q10 fixed-point (`-1024..1024`).
inline fn wv_restore_weight(w_byte: u8) -> i32 {
    let signed_b = (w_byte as! i8) as i32;
    var w = signed_b << 3;
    if w > 0 {
        w += (w + 64) >> 7;
    }
    return w;
}

inline fn wv_is_trailing_tag(src: const u8[:]) -> bool {
    if src.len >= 8 && src[0] == 'A' && src[1] == 'P' && src[2] == 'E' && src[3] == 'T' &&
       src[4] == 'A' && src[5] == 'G' && src[6] == 'E' && src[7] == 'X' {
        return true;
    }
    if src.len >= 3 && src[0] == 'T' && src[1] == 'A' && src[2] == 'G' {
        return true;
    }
    return false;
}

// Parses a 32-byte WavPack `"wvpk"` block header at `src[0..32]`.
//
// Example:
//   let hdr, err = wv_parse_block_header(wv_bytes);
fn wv_parse_block_header(src: const u8[:]) -> WvBlockHeader, CodecError {
    guard src.len >= WV_HEADER_BYTES else {
        return WvBlockHeader { .. }, CodecError.NeedMoreInput;
    }
    guard src[0] == WV_MAGIC_0 && src[1] == WV_MAGIC_1 &&
          src[2] == WV_MAGIC_2 && src[3] == WV_MAGIC_3 else {
        return WvBlockHeader { .. }, CodecError.InvalidMagic;
    }

    let ck_size = codec_read_le_u32(src, 4);
    guard ck_size >= WV_MIN_CK_SIZE && ck_size <= WV_MAX_CK_SIZE else {
        return WvBlockHeader { .. }, CodecError.InvalidHeader;
    }

    let version = codec_read_le_u16(src, 8);
    guard version >= WV_VERSION_MIN && version <= WV_VERSION_MAX else {
        return WvBlockHeader { .. }, CodecError.UnsupportedFormat;
    }

    let idx_hi: u64 = src[10];
    let tot_hi: u64 = src[11];
    let tot_lo: u64 = codec_read_le_u32(src, 12);
    let idx_lo: u64 = codec_read_le_u32(src, 16);
    let bsamp = codec_read_le_u32(src, 20);
    let flags = codec_read_le_u32(src, 24);
    let crc = codec_read_le_u32(src, 28);

    guard (flags & WV_FLAG_DSD_DATA) == 0 else {
        return WvBlockHeader { .. }, CodecError.UnsupportedFormat;
    }

    let unknown_len = tot_lo == 0xFFFF_FFFF && (tot_hi == 0xFF || version < 0x0410);
    let total_samples: u64 = if unknown_len { 0 } else { (tot_hi << 32) | tot_lo };
    let block_index:   u64 = (idx_hi << 32) | idx_lo;

    let is_mono = (flags & WV_FLAG_MONO) != 0;
    let is_false_st = (flags & WV_FLAG_FALSE_STEREO) != 0;
    let coded_ch: u8  = if is_mono { 1 } else { 2 };
    let blk_ch:   u8  = if is_mono && !is_false_st { 1 } else { 2 };
    let sr_code:  i64 = (flags >> 23) & 0x0F;
    let sr:       u32 = if sr_code < 15 { WV_SAMPLE_RATES[sr_code] } else { 0 };

    return WvBlockHeader {
        block_bytes:     (ck_size as i64) + 8,
        version:         version,
        total_samples:   total_samples,
        unknown_length:  unknown_len,
        block_index:     block_index,
        block_samples:   bsamp,
        flags:           flags,
        crc:             crc,
        bytes_per_samp:  ((flags & WV_FLAG_BYTES_MASK) + 1) as! u8,
        block_channels:  blk_ch,
        coded_channels:  coded_ch,
        sample_rate:     sr,
        is_initial:      (flags & WV_FLAG_INITIAL_BLOCK) != 0,
        is_final:        (flags & WV_FLAG_FINAL_BLOCK) != 0,
        is_float:        (flags & WV_FLAG_FLOAT_DATA) != 0,
        is_int32:        (flags & WV_FLAG_INT32_DATA) != 0,
        is_hybrid:       (flags & WV_FLAG_HYBRID) != 0,
        is_joint_stereo: (flags & WV_FLAG_JOINT_STEREO) != 0,
        is_false_stereo: is_false_st,
        shift:           ((flags >> 13) & 0x1F) as! u8,
    }, CodecError.None;
}

// Scans `src[start_off..]` for the next valid WavPack `"wvpk"` block header.
// Returns `(byte_offset, header, found)`.
fn wv_find_sync(src: const u8[:], start_off: i64) -> i64, WvBlockHeader, bool {
    var pos = if start_off > 0 { start_off } else { 0 };
    while pos + WV_HEADER_BYTES <= src.len {
        if src[pos] == WV_MAGIC_0 && src[pos + 1] == WV_MAGIC_1 &&
           src[pos + 2] == WV_MAGIC_2 && src[pos + 3] == WV_MAGIC_3 {
            let hdr, err = wv_parse_block_header(src[pos..]);
            if err.ok() && pos + hdr.block_bytes <= src.len {
                let next_off = pos + hdr.block_bytes;
                if next_off == src.len || wv_is_trailing_tag(src[next_off..]) {
                    return pos, hdr, true;
                }
                if next_off + WV_HEADER_BYTES <= src.len {
                    let _, nerr = wv_parse_block_header(src[next_off..]);
                    if nerr.ok() {
                        return pos, hdr, true;
                    }
                }
            }
        }
        pos += 1;
    }
    return 0, WvBlockHeader { .. }, false;
}

// Single decorrelation pass state (term -3..-1, 1..8, 17, 18).
struct WvPass {
    term:   i8     = 0,
    delta:  u8     = 0,
    weight: i32[2] = [0; 2],
    hist0:  i32[8] = [0; 8],
    hist1:  i32[8] = [0; 8],
}

// Per-block (1 or 2 coded channels) metadata, entropy state, and bitstream cursors.
struct WvBlockState {
    hdr:           WvBlockHeader = WvBlockHeader { .. },
    block_off:     i64           = 0,
    num_passes:    i64           = 0,
    passes:        WvPass[16]    = [WvPass { .. }; 16],
    med0:          u32[3]        = [0; 3],
    med1:          u32[3]        = [0; 3],
    slow_level:    i32[2]        = [0; 2],
    bitrate_acc:   u32[2]        = [0; 2],
    bitrate_delta: i32[2]        = [0; 2],
    error_limit:   u32[2]        = [0; 2],
    zeros_run:     u32           = 0,
    holding_zero:  bool          = false,
    holding_one:   bool          = false,
    skip_zero_run: bool          = false,
    br:            WvLeBitReader = WvLeBitReader { .. },
    brx:           WvLeBitReader = WvLeBitReader { .. },
    has_wv_bs:     bool          = false,
    has_wvx_bs:    bool          = false,
    sent_bits:     u8            = 0,
    i32_zeros:     u8            = 0,
    i32_ones:      u8            = 0,
    i32_dups:      u8            = 0,
    flt_flags:     u8            = 0,
    flt_shift:     u8            = 0,
    flt_max_exp:   u8            = 0,
    flt_max_mag:   u8            = 0,
    crc_acc:       u32           = 0xFFFF_FFFF,
    sample_idx:    i64           = 0,
    total_ch_hint: u8            = 0,
    ch_mask_hint:  u32           = 0,
    sr_hint:       u32           = 0,
}

// Stateful zero-allocation WavPack (.wv) streaming and packet decoder (1..8 ch).
// Pass by reference (`WavPackDecoder&`) and call `init`, `decode_frame_f32`, `decode_chunk`, or `seek_to_frame`.
struct WavPackDecoder {
    sample_rate:      u32             = 0,
    channels:         u8              = 0,
    bits_per_sample:  u8              = 16,
    is_float:         bool            = false,
    total_frames:     u64             = 0,
    channel_mask:     u32             = 0,
    initialized:      bool            = false,
    in_frame:         bool            = false,
    frame_bytes:      i64             = 0,
    frame_samples:    i64             = 0,
    frame_sample_pos: i64             = 0,
    num_blocks:       i64             = 0,
    blocks:           WvBlockState[4] = [WvBlockState { .. }; 4],
}

// Resets streaming frame cursors for seeking while keeping stream header parameters.
fn flush(dec: WavPackDecoder&) {
    dec.in_frame = false;
    dec.frame_bytes = 0;
    dec.frame_samples = 0;
    dec.frame_sample_pos = 0;
    dec.num_blocks = 0;
}

// Resets all WavPack decoder state to uninitialized defaults.
fn reset(dec: WavPackDecoder&) {
    dec.flush();
    dec.sample_rate = 0;
    dec.channels = 0;
    dec.bits_per_sample = 16;
    dec.is_float = false;
    dec.total_frames = 0;
    dec.channel_mask = 0;
    dec.initialized = false;
}

// Returns unified `AudioStreamInfo` descriptor (`format == AudioFormat.Unknown` until `init`).
fn to_audio_info(dec: const WavPackDecoder&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.Unknown,
        sample_rate:     dec.sample_rate,
        channels:        dec.channels,
        bits_per_sample: if dec.is_float { 32 } else { dec.bits_per_sample },
        total_frames:    dec.total_frames,
    };
}

inline fn wv_apply_weight(weight: i32, sample: i32) -> i32 {
    let prod: i64 = (weight as i64) * sample + 512;
    return (prod >> 10) as! i32;
}

inline fn wv_update_weight(weight: i32, delta: i32, source: i32, res: i32, clip: bool) -> i32 {
    guard source != 0 && res != 0 else { return weight; }
    var w = weight;
    if (source ^ res) < 0 {
        w -= delta;
        if clip && w < -1024 {
            w = -1024;
        }
    } else {
        w += delta;
        if clip && w > 1024 {
            w = 1024;
        }
    }
    return w;
}

inline fn wv_bit_length_u32(v: u32) -> i32 {
    if v == 0 {
        return 0;
    }
    let v64: u64 = v;
    return 64 - (clz(v64) as! i32);
}

fn wv_read_egc_suffix(br: WvLeBitReader&, src: const u8[:]) -> u32, bool {
    let t2, ok = br.read_unary_ones(src);
    guard ok else { return 0, false; }
    if t2 < 2 {
        return 16 + t2, true;
    }
    guard t2 <= 24 else { return 0, false; }
    let nbits: i32 = (t2 - 1) as! i32;
    let rem, ok2 = br.read_u32(src, nbits);
    guard ok2 else { return 0, false; }
    return 16 + (((1 as u32) << (nbits as! u32)) | rem), true;
}

fn wv_read_range_code(br: WvLeBitReader&, src: const u8[:], max_code: u32) -> u32, bool {
    if max_code == 0 {
        return 0, true;
    }
    let bc = wv_bit_length_u32(max_code);
    let extra: u32 = ((1 as u32) << (bc as! u32)) - max_code - 1;
    var code: u32 = 0;
    if bc > 1 {
        let c, ok = br.read_u32(src, bc - 1);
        guard ok else { return 0, false; }
        code = c;
    }
    if code >= extra {
        let b = br.read_bit(src);
        guard b >= 0 else { return 0, false; }
        code = (code << 1) + (b as! u32) - extra;
    }
    return code, true;
}

fn wv_parse_decorr_terms(blk: WvBlockState&, payload: const u8[:]) -> CodecError {
    guard payload.len >= 1 && payload.len <= WV_MAX_DECORR_PASSES else {
        return CodecError.InvalidHeader;
    }
    blk.num_passes = payload.len;
    for i in payload.len {
        let b = payload[i];
        let term = ((b & 0x1F) as i32) - 5;
        let valid = (term >= -3 && term <= -1) || (term >= 1 && term <= 8) || term == 17 || term == 18;
        guard valid else { return CodecError.InvalidHeader; }
        if blk.hdr.coded_channels == 1 {
            guard term > 0 else { return CodecError.InvalidHeader; }
        }
        blk.passes[i] = WvPass {
            term:  term as! i8,
            delta: b >> 5,
            ..
        };
    }
    return CodecError.None;
}

fn wv_parse_decorr_weights(blk: WvBlockState&, payload: const u8[:]) {
    let nch: i64 = blk.hdr.coded_channels;
    let np = blk.num_passes;
    guard np >= 0 && np <= blk.passes.len && nch >= 1 && nch <= 2 else { return; }
    var wpos: i64 = 0;
    for i in np {
        for c in nch {
            if wpos < payload.len {
                blk.passes[i].weight[c] = wv_restore_weight(payload[wpos]);
                wpos += 1;
            }
        }
    }
}

fn wv_parse_decorr_samples(blk: WvBlockState&, payload: const u8[:]) {
    let nch: i64 = blk.hdr.coded_channels;
    let np = blk.num_passes;
    guard np >= 0 && np <= blk.passes.len && nch >= 1 && nch <= 2 else { return; }
    var spos: i64 = 0;
    for i in np {
        let t: i64 = blk.passes[i].term;
        if t > 8 {
            for c in nch {
                if spos + 4 <= payload.len {
                    let s0 = wv_exp2_i16(codec_read_le_u16(payload, spos) as! i16);
                    let s1 = wv_exp2_i16(codec_read_le_u16(payload, spos + 2) as! i16);
                    if c == 0 {
                        blk.passes[i].hist0[0] = s0;
                        blk.passes[i].hist0[1] = s1;
                    } else {
                        blk.passes[i].hist1[0] = s0;
                        blk.passes[i].hist1[1] = s1;
                    }
                    spos += 4;
                }
            }
        } else if t > 0 {
            for k in t {
                for c in nch {
                    if spos + 2 <= payload.len && k < 8 {
                        let sv = wv_exp2_i16(codec_read_le_u16(payload, spos) as! i16);
                        if c == 0 {
                            blk.passes[i].hist0[k] = sv;
                        } else {
                            blk.passes[i].hist1[k] = sv;
                        }
                        spos += 2;
                    }
                }
            }
        } else {
            // Negative cross-channel terms (-3..-1) store [hist0[0], hist1[0]].
            if spos + 2 <= payload.len {
                blk.passes[i].hist0[0] = wv_exp2_i16(codec_read_le_u16(payload, spos) as! i16);
                spos += 2;
            }
            if spos + 2 <= payload.len {
                blk.passes[i].hist1[0] = wv_exp2_i16(codec_read_le_u16(payload, spos) as! i16);
                spos += 2;
            }
        }
    }
}

fn wv_parse_subblocks(blk: WvBlockState&, src: const u8[:], block_off: i64, hdr: const WvBlockHeader&) -> CodecError {
    blk = WvBlockState {
        hdr:       hdr,
        block_off: block_off,
        sr_hint:   hdr.sample_rate,
        ..
    };

    var weights_slice = src[0..0];
    var samples_slice = src[0..0];
    var has_weights = false;
    var has_samples = false;
    var has_entropy = false;

    var pos = block_off + WV_HEADER_BYTES;
    let end = block_off + hdr.block_bytes;
    guard pos >= 0 && end >= pos && end <= src.len else { return CodecError.NeedMoreInput; }
    let s = src[..end];

    while pos + 2 <= s.len {
        let meta_id = s[pos];
        var word_sz: i64 = s[pos + 1];
        pos += 2;
        let large = (meta_id & 0x80) != 0;
        let odd = (meta_id & 0x40) != 0;
        if large {
            guard pos + 2 <= s.len else { return CodecError.CorruptedBitstream; }
            let b2: i64 = s[pos];
            let b3: i64 = s[pos + 1];
            word_sz |= (b2 << 8) | (b3 << 16);
            pos += 2;
        }
        let padded_len = word_sz * 2;
        guard pos + padded_len <= s.len else { return CodecError.CorruptedBitstream; }
        guard !(odd && padded_len == 0) else { return CodecError.CorruptedBitstream; }
        let byte_len = if odd { padded_len - 1 } else { padded_len };
        guard byte_len >= 0 && pos + byte_len <= s.len else { return CodecError.CorruptedBitstream; }
        let id: u8 = meta_id & 0x3F;
        let d = s[pos..pos + byte_len];

        match id {
            WV_ID_DUMMY => {},
            WV_ID_ENCODER_INFO => {},
            WV_ID_DECORR_TERMS => {
                let err = wv_parse_decorr_terms(blk, d);
                if !err.ok() { return err; }
            },
            WV_ID_DECORR_WEIGHTS => {
                weights_slice = d;
                has_weights = true;
            },
            WV_ID_DECORR_SAMPLES => {
                samples_slice = d;
                has_samples = true;
            },
            WV_ID_ENTROPY_VARS => {
                let nch: i64 = hdr.coded_channels;
                guard d.len >= nch * 6 else { return CodecError.InvalidHeader; }
                for k in 3 {
                    blk.med0[k] = wv_exp2_u16(codec_read_le_u16(d, k * 2));
                }
                if nch == 2 {
                    for k in 3 {
                        blk.med1[k] = wv_exp2_u16(codec_read_le_u16(d, 6 + k * 2));
                    }
                }
                has_entropy = true;
            },
            WV_ID_HYBRID_PROFILE => {
                let nch: i64 = hdr.coded_channels;
                guard nch >= 1 && nch <= 2 else { return CodecError.InvalidHeader; }
                var hp: i64 = 0;
                if (hdr.flags & WV_FLAG_HYBRID_BITRATE) != 0 {
                    guard d.len >= nch * 2 else { return CodecError.InvalidHeader; }
                    for c in nch {
                        blk.slow_level[c] = wv_exp2_i16(codec_read_le_u16(d, hp) as! i16);
                        hp += 2;
                    }
                }
                guard hp + nch * 2 <= d.len else { return CodecError.InvalidHeader; }
                for c in nch {
                    blk.bitrate_acc[c] = wv_exp2_u16(codec_read_le_u16(d, hp)) << 16;
                    hp += 2;
                }
                if (hdr.flags & WV_FLAG_HYBRID_BITRATE) != 0 {
                    guard hp + nch * 2 <= d.len else { return CodecError.InvalidHeader; }
                    for c in nch {
                        blk.bitrate_delta[c] = wv_exp2_i16(codec_read_le_u16(d, hp) as! i16);
                        hp += 2;
                    }
                }
            },
            WV_ID_FLOAT_INFO => {
                guard d.len >= 4 else { return CodecError.InvalidHeader; }
                blk.flt_flags = d[0];
                blk.flt_shift = d[1];
                blk.flt_max_exp = d[2];
                blk.flt_max_mag = d[3];
                guard blk.flt_shift < 32 else { return CodecError.InvalidHeader; }
            },
            WV_ID_INT32_INFO => {
                guard d.len >= 4 else { return CodecError.InvalidHeader; }
                blk.sent_bits = d[0];
                blk.i32_zeros = d[1];
                blk.i32_ones = d[2];
                blk.i32_dups = d[3];
                guard blk.sent_bits <= 32 && blk.i32_zeros < 32 && blk.i32_ones < 32 && blk.i32_dups < 32 else {
                    return CodecError.InvalidHeader;
                }
            },
            WV_ID_WV_BITSTREAM => {
                blk.br = WvLeBitReader { byte_pos: pos, end_pos: pos + byte_len, .. };
                blk.has_wv_bs = true;
            },
            WV_ID_WVC_BITSTREAM => {},
            WV_ID_WVX_BITSTREAM => {
                guard d.len >= 4 else { return CodecError.InvalidHeader; }
                blk.brx = WvLeBitReader { byte_pos: pos + 4, end_pos: pos + byte_len, .. };
                blk.has_wvx_bs = true;
            },
            WV_ID_CHANNEL_INFO => {
                guard d.len >= 1 else { return CodecError.InvalidHeader; }
                var ch_cnt: i64 = d[0];
                if d.len >= 6 {
                    ch_cnt |= ((d[5] & 0x0F) as i64) << 8;
                }
                guard ch_cnt >= 1 && ch_cnt <= WV_MAX_CHANNELS else {
                    return CodecError.UnsupportedChannelLayout;
                }
                blk.total_ch_hint = ch_cnt as! u8;
                var mask: u32 = 0;
                let mlen = if d.len - 1 < 4 { d.len - 1 } else { 4 };
                for mi in mlen {
                    mask |= (d[1 + mi] as u32) << ((mi * 8) as! u32);
                }
                blk.ch_mask_hint = mask;
            },
            WV_ID_SAMPLE_RATE => {
                guard d.len >= 3 else { return CodecError.InvalidHeader; }
                var custom_sr: u32 = d[0] | ((d[1] as u32) << 8) | ((d[2] as u32) << 16);
                if d.len >= 4 {
                    custom_sr |= ((d[3] & 0x7F) as u32) << 24;
                }
                guard custom_sr >= 1 && custom_sr <= 768000 else {
                    return CodecError.UnsupportedSampleRate;
                }
                blk.sr_hint = custom_sr;
            },
            WV_ID_DSD_BLOCK => {
                return CodecError.UnsupportedFormat;
            },
            _ => {
                guard (id & WV_ID_OPTIONAL_MASK) != 0 || id == WV_ID_SHAPING_WT else {
                    return CodecError.UnsupportedFormat;
                }
            },
        }
        pos += padded_len;
    }

    if hdr.block_samples > 0 {
        guard has_entropy && blk.has_wv_bs else { return CodecError.CorruptedBitstream; }
        guard blk.sr_hint > 0 else { return CodecError.UnsupportedSampleRate; }
    }
    if has_weights {
        wv_parse_decorr_weights(blk, weights_slice);
    }
    if has_samples {
        wv_parse_decorr_samples(blk, samples_slice);
    }
    return CodecError.None;
}

inline fn wv_update_error_limit(blk: WvBlockState&, ch: i64) {
    if (blk.hdr.flags & WV_FLAG_HYBRID_BITRATE) != 0 {
        blk.slow_level[ch] -= (blk.slow_level[ch] + 128) >> 8;
        var acc: i64 = (blk.bitrate_acc[ch] as i64) + blk.bitrate_delta[ch];
        if acc < 0 {
            acc = 0;
        }
        blk.bitrate_acc[ch] = acc as! u32;
        let br_val = (acc >> 16) as i32;
        let diff = blk.slow_level[ch] - br_val;
        if diff <= -0x100 {
            blk.error_limit[ch] = 0;
        } else {
            let clamped = if diff > 0x1FFF { 0x1FFF } else { diff };
            blk.error_limit[ch] = wv_exp2_u16(clamped as! u16);
        }
    } else {
        let log_lim = (blk.bitrate_acc[ch] >> 16) as! u16;
        blk.error_limit[ch] = wv_exp2_u16(log_lim);
    }
}

fn wv_decode_word(blk: WvBlockState&, src: const u8[:], ch: i64) -> i32, bool {
    let nch: i64 = blk.hdr.coded_channels;
    let m1_zero = if nch == 1 { true } else { (blk.med1[0] & ~1) == 0 };

    if blk.zeros_run > 0 {
        blk.zeros_run -= 1;
        if blk.zeros_run == 0 {
            blk.skip_zero_run = true;
        }
        return 0, true;
    }

    if !blk.skip_zero_run && !blk.hdr.is_hybrid && (blk.med0[0] & ~1) == 0 && m1_zero &&
       !blk.holding_zero && !blk.holding_one {
        var t, ok = blk.br.read_unary_ones(src);
        guard ok else { return 0, false; }
        if t == 16 {
            let t_ext, ok2 = wv_read_egc_suffix(blk.br, src);
            guard ok2 else { return 0, false; }
            t = t_ext;
        }
        if t < 2 {
            blk.zeros_run = t;
        } else {
            guard t <= 25 else { return 0, false; }
            let extra, ok3 = blk.br.read_u32(src, (t - 1) as! i32);
            guard ok3 else { return 0, false; }
            blk.zeros_run = ((1 as u32) << (t - 1)) | extra;
        }
        if blk.zeros_run > 0 {
            for k in 3 {
                blk.med0[k] = 0;
                blk.med1[k] = 0;
            }
            blk.zeros_run -= 1;
            if blk.zeros_run == 0 {
                blk.skip_zero_run = true;
            }
            return 0, true;
        }
    }
    blk.skip_zero_run = false;

    var ones_count: u32 = 0;
    if blk.holding_zero {
        ones_count = 0;
        blk.holding_zero = false;
    } else {
        var raw_oc, ok = blk.br.read_unary_ones(src);
        guard ok else { return 0, false; }
        if raw_oc >= 16 {
            let t_ext, ok2 = wv_read_egc_suffix(blk.br, src);
            guard ok2 else { return 0, false; }
            raw_oc = t_ext;
        }
        if blk.holding_one {
            blk.holding_one = (raw_oc & 1) != 0;
            blk.holding_zero = !blk.holding_one;
            ones_count = (raw_oc >> 1) + 1;
        } else {
            blk.holding_zero = (raw_oc & 1) == 0;
            blk.holding_one = (raw_oc & 1) != 0;
            ones_count = raw_oc >> 1;
        }
    }

    let m = if ch == 0 { blk.med0[..] } else { blk.med1[..] };
    guard m.len >= 3 else { return 0, false; }
    var low:  u32 = 0;
    var high: u32 = 0;
    let m0_s = m[0] >> 4;
    let m1_s = m[1] >> 4;
    let m2_s = m[2] >> 4;

    if ones_count == 0 {
        high = m0_s;
        m[0] -= ((m[0] + 126) >> 7) * 2;
    } else if ones_count == 1 {
        low = m0_s + 1;
        high = low + m1_s;
        m[0] += ((m[0] + 128) >> 7) * 5;
        m[1] -= ((m[1] + 62) >> 6) * 2;
    } else if ones_count == 2 {
        low = m0_s + m1_s + 2;
        high = low + m2_s;
        m[0] += ((m[0] + 128) >> 7) * 5;
        m[1] += ((m[1] + 64) >> 6) * 5;
        m[2] -= ((m[2] + 30) >> 5) * 2;
    } else {
        low = m0_s + m1_s + m2_s + 3 + (ones_count - 3) * (m2_s + 1);
        high = low + m2_s;
        m[0] += ((m[0] + 128) >> 7) * 5;
        m[1] += ((m[1] + 64) >> 6) * 5;
        m[2] += ((m[2] + 32) >> 5) * 5;
    }

    var mag: u32 = low;
    if blk.hdr.is_hybrid {
        wv_update_error_limit(blk, ch);
        let elim = blk.error_limit[ch];
        if elim == 0 {
            if high > low {
                let code, ok = wv_read_range_code(blk.br, src, high - low);
                guard ok else { return 0, false; }
                mag = low + code;
            }
        } else {
            let span = elim * 2 + 1;
            let qmax = (high - low) / span;
            let code, ok = wv_read_range_code(blk.br, src, qmax);
            guard ok else { return 0, false; }
            let lo_q = low + code * span;
            let hi_q = if lo_q + elim * 2 < high { lo_q + elim * 2 } else { high };
            mag = (lo_q + hi_q + 1) >> 1;
            if blk.hdr.is_hybrid && (blk.hdr.flags & WV_FLAG_HYBRID_BITRATE) != 0 {
                blk.slow_level[ch] += (wv_bit_length_u32(mag) << 8) - ((blk.slow_level[ch] + 128) >> 8);
            }
            if mag == 0 {
                return 0, true;
            }
        }
    } else if high > low {
        let code, ok = wv_read_range_code(blk.br, src, high - low);
        guard ok else { return 0, false; }
        mag = low + code;
    }

    let sgn = blk.br.read_bit(src);
    guard sgn >= 0 else { return 0, false; }
    let res_u: u32 = if sgn != 0 { (0 - mag) - 1 } else { mag };
    return res_u as! i32, true;
}

fn wv_decorr_mono(blk: WvBlockState&, v0_in: i32, s_idx: i64) -> i32 {
    let np = blk.num_passes;
    guard np >= 0 && np <= blk.passes.len else { return v0_in; }
    var v0 = v0_in;
    var p_idx = np - 1;
    let m_idx = s_idx & 7;
    while p_idx >= 0 {
        guard p_idx < np else { break; }
        let p .= blk.passes[p_idx];
        let t:  i64 = p.term;
        let dl: i32 = p.delta;
        if t == 18 {
            let pred = ((3 * (p.hist0[0] as i64) - p.hist0[1]) >> 1) as! i32;
            let sam = ((v0 as i64) + wv_apply_weight(p.weight[0], pred)) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, pred, v0, false);
            p.hist0[1] = p.hist0[0];
            p.hist0[0] = sam;
            v0 = sam;
        } else if t == 17 {
            let pred = (2 * (p.hist0[0] as i64) - p.hist0[1]) as! i32;
            let sam = ((v0 as i64) + wv_apply_weight(p.weight[0], pred)) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, pred, v0, false);
            p.hist0[1] = p.hist0[0];
            p.hist0[0] = sam;
            v0 = sam;
        } else if t >= 1 && t <= 8 {
            let prev_idx = (s_idx - t) & 7;
            let pred = p.hist0[prev_idx];
            let sam = ((v0 as i64) + wv_apply_weight(p.weight[0], pred)) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, pred, v0, false);
            p.hist0[m_idx] = sam;
            v0 = sam;
        }
        p_idx -= 1;
    }
    return v0;
}

fn wv_decorr_stereo(blk: WvBlockState&, v0_in: i32, v1_in: i32, s_idx: i64) -> i32, i32 {
    let np = blk.num_passes;
    guard np >= 0 && np <= blk.passes.len else { return v0_in, v1_in; }
    var v0 = v0_in;
    var v1 = v1_in;
    var p_idx = np - 1;
    let m_idx = s_idx & 7;
    while p_idx >= 0 {
        guard p_idx < np else { break; }
        let p .= blk.passes[p_idx];
        let t:  i64 = p.term;
        let dl: i32 = p.delta;
        if t == 18 {
            let pr0 = ((3 * (p.hist0[0] as i64) - p.hist0[1]) >> 1) as! i32;
            let s0 = ((v0 as i64) + wv_apply_weight(p.weight[0], pr0)) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, pr0, v0, false);
            p.hist0[1] = p.hist0[0];
            p.hist0[0] = s0;
            v0 = s0;

            let pr1 = ((3 * (p.hist1[0] as i64) - p.hist1[1]) >> 1) as! i32;
            let s1 = ((v1 as i64) + wv_apply_weight(p.weight[1], pr1)) as! i32;
            p.weight[1] = wv_update_weight(p.weight[1], dl, pr1, v1, false);
            p.hist1[1] = p.hist1[0];
            p.hist1[0] = s1;
            v1 = s1;
        } else if t == 17 {
            let pr0 = (2 * (p.hist0[0] as i64) - p.hist0[1]) as! i32;
            let s0 = ((v0 as i64) + wv_apply_weight(p.weight[0], pr0)) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, pr0, v0, false);
            p.hist0[1] = p.hist0[0];
            p.hist0[0] = s0;
            v0 = s0;

            let pr1 = (2 * (p.hist1[0] as i64) - p.hist1[1]) as! i32;
            let s1 = ((v1 as i64) + wv_apply_weight(p.weight[1], pr1)) as! i32;
            p.weight[1] = wv_update_weight(p.weight[1], dl, pr1, v1, false);
            p.hist1[1] = p.hist1[0];
            p.hist1[0] = s1;
            v1 = s1;
        } else if t >= 1 && t <= 8 {
            let prev_idx = (s_idx - t) & 7;
            let pr0 = p.hist0[prev_idx];
            let s0 = ((v0 as i64) + wv_apply_weight(p.weight[0], pr0)) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, pr0, v0, false);
            p.hist0[m_idx] = s0;
            v0 = s0;

            let pr1 = p.hist1[prev_idx];
            let s1 = ((v1 as i64) + wv_apply_weight(p.weight[1], pr1)) as! i32;
            p.weight[1] = wv_update_weight(p.weight[1], dl, pr1, v1, false);
            p.hist1[m_idx] = s1;
            v1 = s1;
        } else if t == -1 {
            let s0 = ((v0 as i64) + wv_apply_weight(p.weight[0], p.hist0[0])) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, p.hist0[0], v0, true);
            let s1 = ((v1 as i64) + wv_apply_weight(p.weight[1], s0)) as! i32;
            p.weight[1] = wv_update_weight(p.weight[1], dl, s0, v1, true);
            p.hist0[0] = s1;
            v0 = s0;
            v1 = s1;
        } else if t == -2 {
            let s1 = ((v1 as i64) + wv_apply_weight(p.weight[1], p.hist1[0])) as! i32;
            p.weight[1] = wv_update_weight(p.weight[1], dl, p.hist1[0], v1, true);
            let s0 = ((v0 as i64) + wv_apply_weight(p.weight[0], s1)) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, s1, v0, true);
            p.hist1[0] = s0;
            v0 = s0;
            v1 = s1;
        } else if t == -3 {
            let s0 = ((v0 as i64) + wv_apply_weight(p.weight[0], p.hist0[0])) as! i32;
            p.weight[0] = wv_update_weight(p.weight[0], dl, p.hist0[0], v0, true);
            let s1 = ((v1 as i64) + wv_apply_weight(p.weight[1], p.hist1[0])) as! i32;
            p.weight[1] = wv_update_weight(p.weight[1], dl, p.hist1[0], v1, true);
            p.hist0[0] = s1;
            p.hist1[0] = s0;
            v0 = s0;
            v1 = s1;
        }
        p_idx -= 1;
    }
    return v0, v1;
}

fn wv_reconstruct_int32(blk: WvBlockState&, src: const u8[:], raw_val: i32) -> i32, bool {
    var v = raw_val;
    if blk.hdr.is_int32 {
        if blk.sent_bits > 0 && blk.has_wvx_bs {
            let extra, ok = blk.brx.read_u32(src, blk.sent_bits);
            guard ok else { return 0, false; }
            if blk.sent_bits == 32 {
                v = extra as! i32;
            } else {
                v = (((v as! u32) << blk.sent_bits) | extra) as! i32;
            }
        }
        if blk.i32_zeros > 0 {
            v = ((v as! u32) << blk.i32_zeros) as! i32;
        } else if blk.i32_ones > 0 {
            let sh: u32 = blk.i32_ones;
            v = (((((v as i64) + 1) as! u32) << sh) - 1) as! i32;
        } else if blk.i32_dups > 0 {
            let sh:   u32 = blk.i32_dups;
            let fill: u32 = if (v & 1) != 0 { ((1 as u32) << sh) - 1 } else { 0 };
            v = (((v as! u32) << sh) | fill) as! i32;
        }
    }
    if blk.hdr.shift > 0 {
        v = ((v as! u32) << blk.hdr.shift) as! i32;
    }
    return v, true;
}

fn wv_reconstruct_float(blk: WvBlockState&, src: const u8[:], raw_val: i32) -> f32, bool {
    let ff = blk.flt_flags;
    let fs: u32 = blk.flt_shift;
    if raw_val == 0 {
        if (ff & WV_FLT_ZEROS_SENT) != 0 && blk.has_wvx_bs {
            let b = blk.brx.read_bit(src);
            guard b >= 0 else { return 0.0, false; }
            if b != 0 {
                let mant, ok_m = blk.brx.read_u32(src, 23);
                guard ok_m else { return 0.0, false; }
                let exp, ok_e = blk.brx.read_u32(src, 8);
                guard ok_e else { return 0.0, false; }
                let neg = blk.brx.read_bit(src);
                guard neg >= 0 else { return 0.0, false; }
                let bits = ((neg as! u32) << 31) | (exp << 23) | mant;
                if (bits & 0x7F80_0000) == 0x7F80_0000 {
                    return 0.0, true;
                }
                return binary::f32_of_bits(bits), true;
            }
        }
        var neg: u32 = 0;
        if (ff & WV_FLT_NEG_ZEROS) != 0 && blk.has_wvx_bs {
            let s = blk.brx.read_bit(src);
            guard s >= 0 else { return 0.0, false; }
            neg = s as! u32;
        }
        return binary::f32_of_bits(neg << 31), true;
    }

    let neg: u32 = if raw_val < 0 { 1 } else { 0 };
    var mag: u32 = if raw_val < 0 { 0 - (raw_val as! u32) } else { raw_val as! u32 };

    if fs > 0 {
        mag <<= fs;
        let fill_mask: u32 = ((1 as u32) << fs) - 1;
        if (ff & WV_FLT_SHIFT_ONES) != 0 {
            mag |= fill_mask;
        } else if (ff & WV_FLT_SHIFT_SAME) != 0 {
            if (mag & ((1 as u32) << fs)) != 0 {
                mag |= fill_mask;
            }
        } else if (ff & WV_FLT_SHIFT_SENT) != 0 && blk.has_wvx_bs {
            let extra, ok = blk.brx.read_u32(src, fs as! i32);
            guard ok else { return 0.0, false; }
            mag |= extra;
        }
    }

    if mag >= 0x0100_0000 {
        if (ff & WV_FLT_EXCEPTIONS) != 0 && blk.has_wvx_bs {
            guard blk.brx.read_bit(src) >= 0 else { return 0.0, false; }
        }
        return 0.0, true;
    }

    var exp: u32 = blk.flt_max_exp;
    if exp > 0 && mag > 0 && (mag & 0x0080_0000) == 0 {
        let lz:   i32 = (clz(mag) as! i32) - 40;
        let scnt: i32 = if lz > (exp as! i32) { exp as! i32 } else { lz };
        if scnt > 0 {
            exp -= scnt as! u32;
            let sh:        u32 = scnt as! u32;
            let fill_mask: u32 = ((1 as u32) << sh) - 1;
            if (ff & WV_FLT_SHIFT_ONES) != 0 {
                mag = (mag << sh) | fill_mask;
            } else if (ff & WV_FLT_SHIFT_SAME) != 0 {
                let fill: u32 = if (mag & 1) != 0 { fill_mask } else { 0 };
                mag = (mag << sh) | fill;
            } else {
                mag <<= sh;
            }
            if (ff & WV_FLT_SHIFT_SENT) != 0 && blk.has_wvx_bs {
                let extra, ok = blk.brx.read_u32(src, scnt);
                guard ok else { return 0.0, false; }
                mag |= extra;
            }
        }
    }

    let fbits = (neg << 31) | (exp << 23) | (mag & 0x007F_FFFF);
    if (fbits & 0x7F80_0000) == 0x7F80_0000 {
        return 0.0, true;
    }
    return binary::f32_of_bits(fbits), true;
}

inline fn wv_int32_to_f32(v: i32, bytes_per_samp: u8) -> f32 {
    if bytes_per_samp == 1 {
        return v * (1.0 / 128.0);
    }
    if bytes_per_samp == 2 {
        return v * (1.0 / 32768.0);
    }
    if bytes_per_samp == 3 {
        return v * (1.0 / 8388608.0);
    }
    return (v * (1.0 / 2147483648.0)) as f32;
}

// Parses all blocks of one complete WavPack frame (`INITIAL_BLOCK` through `FINAL_BLOCK`) at `src[0..]`.
fn wv_prepare_frame(dec: WavPackDecoder&, src: const u8[:]) -> CodecError {
    guard src.len >= WV_HEADER_BYTES else { return CodecError.NeedMoreInput; }

    var off:       i64  = 0;
    var blk_idx:   i64  = 0;
    var total_ch:  i64  = 0;
    var exp_bsamp: u32  = 0;
    var sr_found:  u32  = 0;
    var bps_found: u8   = 0;
    var flt_found: bool = false;
    var ch_hint:   u8   = 0;
    var mask_hint: u32  = 0;

    loop {
        guard blk_idx < WV_MAX_BLOCKS_PER_FR else { return CodecError.UnsupportedChannelLayout; }
        guard off >= 0 && off + WV_HEADER_BYTES <= src.len else { return CodecError.NeedMoreInput; }
        let hdr, herr = wv_parse_block_header(src[off..]);
        if !herr.ok() { return herr; }
        guard off + hdr.block_bytes <= src.len else { return CodecError.NeedMoreInput; }

        if blk_idx == 0 {
            guard hdr.is_initial else { return CodecError.InvalidHeader; }
            exp_bsamp = hdr.block_samples;
            bps_found = hdr.bytes_per_samp;
            flt_found = hdr.is_float;
        } else {
            guard !hdr.is_initial else { return CodecError.InvalidHeader; }
            guard hdr.block_samples == exp_bsamp && hdr.block_index == dec.blocks[0].hdr.block_index else {
                return CodecError.InvalidHeader;
            }
        }

        let berr = wv_parse_subblocks(dec.blocks[blk_idx], src, off, hdr);
        if !berr.ok() { return berr; }

        if dec.blocks[blk_idx].sr_hint > 0 {
            sr_found = dec.blocks[blk_idx].sr_hint;
        }
        if dec.blocks[blk_idx].total_ch_hint > 0 {
            ch_hint = dec.blocks[blk_idx].total_ch_hint;
            mask_hint = dec.blocks[blk_idx].ch_mask_hint;
        }

        total_ch += hdr.block_channels;
        off += hdr.block_bytes;
        blk_idx += 1;

        if hdr.is_final {
            break;
        }
    }

    guard total_ch >= 1 && total_ch <= WV_MAX_CHANNELS else {
        return CodecError.UnsupportedChannelLayout;
    }
    if ch_hint > 0 {
        guard ch_hint == total_ch else { return CodecError.InvalidHeader; }
    }
    guard sr_found > 0 else { return CodecError.UnsupportedSampleRate; }

    dec.sample_rate = sr_found;
    dec.channels = total_ch as! u8;
    dec.bits_per_sample = if flt_found { 32 } else { bps_found * 8 };
    dec.is_float = flt_found;
    if mask_hint != 0 {
        dec.channel_mask = mask_hint;
    }
    if !dec.blocks[0].hdr.unknown_length && dec.blocks[0].hdr.total_samples > 0 {
        dec.total_frames = dec.blocks[0].hdr.total_samples;
    }
    dec.num_blocks = blk_idx;
    dec.frame_bytes = off;
    dec.frame_samples = exp_bsamp;
    dec.frame_sample_pos = 0;
    dec.in_frame = true;
    dec.initialized = true;
    return CodecError.None;
}

fn wv_step_block_raw(blk: WvBlockState&, src: const u8[:], s_idx: i64) -> i32, i32, CodecError {
    if blk.hdr.coded_channels == 1 {
        let w0, ok0 = wv_decode_word(blk, src, 0);
        guard ok0 else { return 0, 0, CodecError.CorruptedBitstream; }
        let s0 = wv_decorr_mono(blk, w0, s_idx);
        blk.crc_acc = blk.crc_acc * 3 + (s0 as! u32);
        return s0, s0, CodecError.None;
    }

    let w0, ok0 = wv_decode_word(blk, src, 0);
    guard ok0 else { return 0, 0, CodecError.CorruptedBitstream; }
    let w1, ok1 = wv_decode_word(blk, src, 1);
    guard ok1 else { return 0, 0, CodecError.CorruptedBitstream; }

    var s0, s1 = wv_decorr_stereo(blk, w0, w1, s_idx);
    if blk.hdr.is_joint_stereo {
        s1 = ((s1 as i64) - (s0 >> 1)) as! i32;
        s0 = ((s0 as i64) + s1) as! i32;
    }
    blk.crc_acc = blk.crc_acc * 3 + (s0 as! u32);
    blk.crc_acc = blk.crc_acc * 3 + (s1 as! u32);
    return s0, s1, CodecError.None;
}

// Fast register-cached refill up to 64 bits within `[bpos, lim)`.
inline fn wv_refill_local(src: const u8[:], lim: i64, bpos: i64&, bbuf: u64&, bcnt: i32&) {
    var bp = bpos;
    let end = if lim < src.len { lim } else { src.len };
    if bcnt <= 32 && bp >= 0 && bp <= end - 4 && bp <= src.len - 4 {
        let w: u64 = ((src[bp + 3] as u64) << 24) |
            ((src[bp + 2] as u64) << 16) |
            ((src[bp + 1] as u64) << 8) |
            src[bp];
        bbuf |= w << (bcnt as! u64);
        bcnt += 32;
        bp += 4;
    }
    while bcnt <= 56 {
        guard bp >= 0 && bp < end && bp < src.len else { break; }
        bbuf |= (src[bp] as u64) << (bcnt as! u64);
        bcnt += 8;
        bp += 1;
    }
    bpos = bp;
}

// Decodes one lossless WavPack entropy word using register-cached bitstream, flags, and median state.
inline fn wv_decode_word_lossless_local(
    blk:     WvBlockState&,
    src:     const u8[:],
    lim:     i64,
    bpos:    i64&,
    bbuf:    u64&,
    bcnt:    i32&,
    zrun:    u32&,
    skip_zr: bool&,
    hzero:   bool&,
    hone:    bool&,
    m0:      u32&,
    m1:      u32&,
    m2:      u32&,
    m_other: u32,
    nch:     i64,
    out_val: i32&,
) -> bool {
    if zrun > 0 {
        zrun -= 1;
        if zrun == 0 {
            skip_zr = true;
        }
        out_val = 0;
        return true;
    }

    let m1_zero = if nch == 1 { true } else { (m_other & ~1) == 0 };
    if !skip_zr && (m0 & ~1) == 0 && m1_zero && !hzero && !hone {
        blk.br.byte_pos = bpos;
        blk.br.bit_buf = bbuf;
        blk.br.bit_count = bcnt;
        var t, ok = blk.br.read_unary_ones(src);
        guard ok else { return false; }
        if t == 16 {
            let t_ext, ok2 = wv_read_egc_suffix(blk.br, src);
            guard ok2 else { return false; }
            t = t_ext;
        }
        if t < 2 {
            zrun = t;
        } else {
            guard t <= 25 else { return false; }
            let extra, ok3 = blk.br.read_u32(src, (t - 1) as! i32);
            guard ok3 else { return false; }
            zrun = ((1 as u32) << (t - 1)) | extra;
        }
        bpos = blk.br.byte_pos;
        bbuf = blk.br.bit_buf;
        bcnt = blk.br.bit_count;
        if zrun > 0 {
            m0 = 0;
            m1 = 0;
            m2 = 0;
            blk.med0[0] = 0; blk.med0[1] = 0; blk.med0[2] = 0;
            blk.med1[0] = 0; blk.med1[1] = 0; blk.med1[2] = 0;
            zrun -= 1;
            if zrun == 0 {
                skip_zr = true;
            }
            out_val = 0;
            return true;
        }
    }
    skip_zr = false;

    var ones_count: u32 = 0;
    if hzero {
        ones_count = 0;
        hzero = false;
    } else {
        var raw_oc: u32 = 0;
        if bcnt < 17 {
            wv_refill_local(src, lim, bpos, bbuf, bcnt);
        }
        let inv = ~bbuf;
        let tz = if inv != 0 { ctz(inv) as! i32 } else { 64 };
        if tz < bcnt && tz < 16 {
            raw_oc = tz as! u32;
            let drop = tz + 1;
            bbuf >>= (drop as! u64);
            bcnt -= drop;
        } else {
            blk.br.byte_pos = bpos;
            blk.br.bit_buf = bbuf;
            blk.br.bit_count = bcnt;
            let rc, ok = blk.br.read_unary_ones(src);
            guard ok else { return false; }
            raw_oc = rc;
            if raw_oc >= 16 {
                let t_ext, ok2 = wv_read_egc_suffix(blk.br, src);
                guard ok2 else { return false; }
                raw_oc = t_ext;
            }
            bpos = blk.br.byte_pos;
            bbuf = blk.br.bit_buf;
            bcnt = blk.br.bit_count;
        }
        if hone {
            hone = (raw_oc & 1) != 0;
            hzero = !hone;
            ones_count = (raw_oc >> 1) + 1;
        } else {
            hzero = (raw_oc & 1) == 0;
            hone = (raw_oc & 1) != 0;
            ones_count = raw_oc >> 1;
        }
    }

    var low:  u32 = 0;
    var high: u32 = 0;
    let m0_s = m0 >> 4;
    let m1_s = m1 >> 4;
    let m2_s = m2 >> 4;
    if ones_count == 0 {
        high = m0_s;
        m0 -= ((m0 + 126) >> 7) * 2;
    } else if ones_count == 1 {
        low = m0_s + 1;
        high = low + m1_s;
        m0 += ((m0 + 128) >> 7) * 5;
        m1 -= ((m1 + 62) >> 6) * 2;
    } else if ones_count == 2 {
        low = m0_s + m1_s + 2;
        high = low + m2_s;
        m0 += ((m0 + 128) >> 7) * 5;
        m1 += ((m1 + 64) >> 6) * 5;
        m2 -= ((m2 + 30) >> 5) * 2;
    } else {
        low = m0_s + m1_s + m2_s + 3 + (ones_count - 3) * (m2_s + 1);
        high = low + m2_s;
        m0 += ((m0 + 128) >> 7) * 5;
        m1 += ((m1 + 64) >> 6) * 5;
        m2 += ((m2 + 32) >> 5) * 5;
    }

    var mag: u32 = low;
    if high > low {
        let max_code = high - low;
        let bc = wv_bit_length_u32(max_code);
        let extra: u32 = ((1 as u32) << (bc as! u32)) - max_code - 1;
        var code: u32 = 0;
        if bc > 1 {
            let nbits = bc - 1;
            if bcnt < nbits {
                wv_refill_local(src, lim, bpos, bbuf, bcnt);
                guard bcnt >= nbits else { return false; }
            }
            let mask: u64 = ((1 as u64) << (nbits as! u64)) - 1;
            code = (bbuf & mask) as! u32;
            bbuf >>= (nbits as! u64);
            bcnt -= nbits;
        }
        if code >= extra {
            if bcnt == 0 {
                wv_refill_local(src, lim, bpos, bbuf, bcnt);
                guard bcnt > 0 else { return false; }
            }
            let b = (bbuf & 1) as! u32;
            bbuf >>= 1;
            bcnt -= 1;
            code = (code << 1) + b - extra;
        }
        mag = low + code;
    }

    if bcnt == 0 {
        wv_refill_local(src, lim, bpos, bbuf, bcnt);
        guard bcnt > 0 else { return false; }
    }
    let sgn = bbuf & 1;
    bbuf >>= 1;
    bcnt -= 1;
    let res_u: u32 = if sgn != 0 { (0 - mag) - 1 } else { mag };
    out_val = res_u as! i32;
    return true;
}

// Batch-decodes `n` lossless residual frames into `s0`/`s1`.
fn wv_decode_words_batch_lossless(
    blk: WvBlockState&,
    src: const u8[:],
    n:   i64,
    s0:  i32[:],
    s1:  i32[:],
) -> bool {
    guard n >= 0 && n <= s0.len && n <= s1.len else { return false; }
    let nch: i64 = blk.hdr.coded_channels;
    let lim = min(blk.br.end_pos, src.len);
    var bpos = blk.br.byte_pos;
    var bbuf = blk.br.bit_buf;
    var bcnt = blk.br.bit_count;
    var zrun = blk.zeros_run;
    var skip_zr = blk.skip_zero_run;
    var hzero = blk.holding_zero;
    var hone = blk.holding_one;
    var m00 = blk.med0[0]; var m01 = blk.med0[1]; var m02 = blk.med0[2];
    var m10 = blk.med1[0]; var m11 = blk.med1[1]; var m12 = blk.med1[2];

    defer {
        blk.br.byte_pos = bpos;
        blk.br.bit_buf = bbuf;
        blk.br.bit_count = bcnt;
        blk.zeros_run = zrun;
        blk.skip_zero_run = skip_zr;
        blk.holding_zero = hzero;
        blk.holding_one = hone;
        blk.med0[0] = m00; blk.med0[1] = m01; blk.med0[2] = m02;
        blk.med1[0] = m10; blk.med1[1] = m11; blk.med1[2] = m12;
    }

    if nch == 1 {
        for f in n {
            var v0: i32 = 0;
            guard wv_decode_word_lossless_local(blk, src, lim, bpos, bbuf, bcnt, zrun, skip_zr, hzero, hone, m00, m01, m02, 0, 1, v0) else {
                return false;
            }
            s0[f] = v0;
        }
        return true;
    }

    for f in n {
        if zrun >= 2 {
            s0[f] = 0;
            s1[f] = 0;
            zrun -= 2;
            if zrun == 0 {
                skip_zr = true;
            }
            continue;
        }
        var v0: i32 = 0;
        var v1: i32 = 0;
        guard wv_decode_word_lossless_local(blk, src, lim, bpos, bbuf, bcnt, zrun, skip_zr, hzero, hone, m00, m01, m02, m10, 2, v0) else {
            return false;
        }
        guard wv_decode_word_lossless_local(blk, src, lim, bpos, bbuf, bcnt, zrun, skip_zr, hzero, hone, m10, m11, m12, m00, 2, v1) else {
            return false;
        }
        if zrun > 0 {
            m00 = 0; m01 = 0; m02 = 0;
            m10 = 0; m11 = 0; m12 = 0;
        }
        s0[f] = v0;
        s1[f] = v1;
    }
    return true;
}

// Pass-outer batch decorrelation for mono frames (`n <= 256`).
checkfree fn wv_decorr_batch_mono(blk: WvBlockState&, s0: i32[:], n: i64, start_s_idx: i64) {
    guard n >= 0 && n <= s0.len && blk.num_passes >= 0 && blk.num_passes <= WV_MAX_DECORR_PASSES else { return; }
    var p_idx = blk.num_passes - 1;
    while p_idx >= 0 {
        guard p_idx < blk.passes.len else { break; }
        let p .= blk.passes[p_idx];
        let t:  i64 = p.term;
        let dl: i32 = p.delta;
        var w0 = p.weight[0];
        if t == 18 {
            var h0a = p.hist0[0];
            var h0b = p.hist0[1];
            for i in n {
                let v0 = s0[i];
                let pred = ((3 * (h0a as i64) - h0b) >> 1) as! i32;
                let sam = ((v0 as i64) + wv_apply_weight(w0, pred)) as! i32;
                w0 = wv_update_weight(w0, dl, pred, v0, false);
                h0b = h0a;
                h0a = sam;
                s0[i] = sam;
            }
            p.hist0[0] = h0a;
            p.hist0[1] = h0b;
        } else if t == 17 {
            var h0a = p.hist0[0];
            var h0b = p.hist0[1];
            for i in n {
                let v0 = s0[i];
                let pred = (2 * (h0a as i64) - h0b) as! i32;
                let sam = ((v0 as i64) + wv_apply_weight(w0, pred)) as! i32;
                w0 = wv_update_weight(w0, dl, pred, v0, false);
                h0b = h0a;
                h0a = sam;
                s0[i] = sam;
            }
            p.hist0[0] = h0a;
            p.hist0[1] = h0b;
        } else if t >= 1 && t <= 8 {
            var h0: i32[8] = [0; 8];
            for k in 8 { h0[k] = p.hist0[k]; }
            for i in n {
                let cur = start_s_idx + i;
                let prev_idx = (cur - t) & 7;
                let m_idx = cur & 7;
                let v0 = s0[i];
                let pred = h0[prev_idx];
                let sam = ((v0 as i64) + wv_apply_weight(w0, pred)) as! i32;
                w0 = wv_update_weight(w0, dl, pred, v0, false);
                h0[m_idx] = sam;
                s0[i] = sam;
            }
            for k in 8 { p.hist0[k] = h0[k]; }
        }
        p.weight[0] = w0;
        p_idx -= 1;
    }
}

// Pass-outer batch decorrelation for stereo frames (`n <= 256`).
checkfree fn wv_decorr_batch_stereo(blk: WvBlockState&, s0: i32[:], s1: i32[:], n: i64, start_s_idx: i64) {
    guard n >= 0 && n <= s0.len && n <= s1.len && blk.num_passes >= 0 && blk.num_passes <= WV_MAX_DECORR_PASSES else {
        return;
    }
    var p_idx = blk.num_passes - 1;
    while p_idx >= 0 {
        guard p_idx < blk.passes.len else { break; }
        let p .= blk.passes[p_idx];
        let t:  i64 = p.term;
        let dl: i32 = p.delta;
        var w0 = p.weight[0];
        var w1 = p.weight[1];
        if t == 18 {
            var h0a = p.hist0[0]; var h0b = p.hist0[1];
            var h1a = p.hist1[0]; var h1b = p.hist1[1];
            for i in n {
                let v0 = s0[i];
                let pr0 = ((3 * (h0a as i64) - h0b) >> 1) as! i32;
                let o0 = ((v0 as i64) + wv_apply_weight(w0, pr0)) as! i32;
                w0 = wv_update_weight(w0, dl, pr0, v0, false);
                h0b = h0a; h0a = o0; s0[i] = o0;

                let v1 = s1[i];
                let pr1 = ((3 * (h1a as i64) - h1b) >> 1) as! i32;
                let o1 = ((v1 as i64) + wv_apply_weight(w1, pr1)) as! i32;
                w1 = wv_update_weight(w1, dl, pr1, v1, false);
                h1b = h1a; h1a = o1; s1[i] = o1;
            }
            p.hist0[0] = h0a; p.hist0[1] = h0b;
            p.hist1[0] = h1a; p.hist1[1] = h1b;
        } else if t == 17 {
            var h0a = p.hist0[0]; var h0b = p.hist0[1];
            var h1a = p.hist1[0]; var h1b = p.hist1[1];
            for i in n {
                let v0 = s0[i];
                let pr0 = (2 * (h0a as i64) - h0b) as! i32;
                let o0 = ((v0 as i64) + wv_apply_weight(w0, pr0)) as! i32;
                w0 = wv_update_weight(w0, dl, pr0, v0, false);
                h0b = h0a; h0a = o0; s0[i] = o0;

                let v1 = s1[i];
                let pr1 = (2 * (h1a as i64) - h1b) as! i32;
                let o1 = ((v1 as i64) + wv_apply_weight(w1, pr1)) as! i32;
                w1 = wv_update_weight(w1, dl, pr1, v1, false);
                h1b = h1a; h1a = o1; s1[i] = o1;
            }
            p.hist0[0] = h0a; p.hist0[1] = h0b;
            p.hist1[0] = h1a; p.hist1[1] = h1b;
        } else if t >= 1 && t <= 8 {
            var h0: i32[8] = [0; 8];
            var h1: i32[8] = [0; 8];
            for k in 8 { h0[k] = p.hist0[k]; h1[k] = p.hist1[k]; }
            for i in n {
                let cur = start_s_idx + i;
                let prev_idx = (cur - t) & 7;
                let m_idx = cur & 7;

                let v0 = s0[i];
                let pr0 = h0[prev_idx];
                let o0 = ((v0 as i64) + wv_apply_weight(w0, pr0)) as! i32;
                w0 = wv_update_weight(w0, dl, pr0, v0, false);
                h0[m_idx] = o0; s0[i] = o0;

                let v1 = s1[i];
                let pr1 = h1[prev_idx];
                let o1 = ((v1 as i64) + wv_apply_weight(w1, pr1)) as! i32;
                w1 = wv_update_weight(w1, dl, pr1, v1, false);
                h1[m_idx] = o1; s1[i] = o1;
            }
            for k in 8 { p.hist0[k] = h0[k]; p.hist1[k] = h1[k]; }
        } else if t == -1 {
            var h00 = p.hist0[0];
            for i in n {
                let v0 = s0[i];
                let v1 = s1[i];
                let o0 = ((v0 as i64) + wv_apply_weight(w0, h00)) as! i32;
                w0 = wv_update_weight(w0, dl, h00, v0, true);
                let o1 = ((v1 as i64) + wv_apply_weight(w1, o0)) as! i32;
                w1 = wv_update_weight(w1, dl, o0, v1, true);
                h00 = o1;
                s0[i] = o0;
                s1[i] = o1;
            }
            p.hist0[0] = h00;
        } else if t == -2 {
            var h10 = p.hist1[0];
            for i in n {
                let v0 = s0[i];
                let v1 = s1[i];
                let o1 = ((v1 as i64) + wv_apply_weight(w1, h10)) as! i32;
                w1 = wv_update_weight(w1, dl, h10, v1, true);
                let o0 = ((v0 as i64) + wv_apply_weight(w0, o1)) as! i32;
                w0 = wv_update_weight(w0, dl, o1, v0, true);
                h10 = o0;
                s0[i] = o0;
                s1[i] = o1;
            }
            p.hist1[0] = h10;
        } else if t == -3 {
            var h00 = p.hist0[0];
            var h10 = p.hist1[0];
            for i in n {
                let v0 = s0[i];
                let v1 = s1[i];
                let o0 = ((v0 as i64) + wv_apply_weight(w0, h00)) as! i32;
                w0 = wv_update_weight(w0, dl, h00, v0, true);
                let o1 = ((v1 as i64) + wv_apply_weight(w1, h10)) as! i32;
                w1 = wv_update_weight(w1, dl, h10, v1, true);
                h00 = o1;
                h10 = o0;
                s0[i] = o0;
                s1[i] = o1;
            }
            p.hist0[0] = h00;
            p.hist1[0] = h10;
        }
        p.weight[0] = w0;
        p.weight[1] = w1;
        p_idx -= 1;
    }
}

// Finalizes joint-stereo unmix, CRC32, shift, and `f32` conversion for a lossless batch (`n <= 256`).
checkfree fn wv_finalize_batch_f32(
    blk:     WvBlockState&,
    s0:      const i32[:],
    s1:      const i32[:],
    n:       i64,
    out_f32: f32[:],
) {
    let blk_ch: i64 = blk.hdr.block_channels;
    guard n >= 0 && n <= s0.len && n <= s1.len && blk_ch > 0 && n * blk_ch <= out_f32.len else { return; }
    let bps = blk.hdr.bytes_per_samp;
    let shift = blk.hdr.shift;
    let scale: f32 = if bps == 1 {
        1.0 / 128.0
    } else if bps == 2 {
        1.0 / 32768.0
    } else if bps == 3 {
        1.0 / 8388608.0
    } else {
        1.0 / 2147483648.0
    };
    var crc = blk.crc_acc;

    if blk.hdr.coded_channels == 1 {
        if blk_ch == 1 {
            guard n <= out_f32.len else { return; }
            for i in n {
                var v0 = s0[i];
                crc = crc * 3 + (v0 as! u32);
                if shift > 0 { v0 = ((v0 as! u32) << shift) as! i32; }
                out_f32[i] = if bps <= 3 { v0 * scale } else { (v0 * (1.0 / 2147483648.0)) as f32 };
            }
        } else if blk_ch == 2 {
            guard n * 2 <= out_f32.len else { return; }
            for i in n {
                var v0 = s0[i];
                crc = crc * 3 + (v0 as! u32);
                if shift > 0 { v0 = ((v0 as! u32) << shift) as! i32; }
                let fv: f32 = if bps <= 3 { v0 * scale } else { (v0 * (1.0 / 2147483648.0)) as f32 };
                out_f32[i * 2] = fv;
                out_f32[i * 2 + 1] = fv;
            }
        }
        blk.crc_acc = crc;
        return;
    }

    guard blk_ch == 2 && n * 2 <= out_f32.len else { return; }
    let is_js = blk.hdr.is_joint_stereo;
    for i in n {
        var v0 = s0[i];
        var v1 = s1[i];
        if is_js {
            v1 = ((v1 as i64) - (v0 >> 1)) as! i32;
            v0 = ((v0 as i64) + v1) as! i32;
        }
        crc = crc * 3 + (v0 as! u32);
        crc = crc * 3 + (v1 as! u32);
        if shift > 0 {
            v0 = ((v0 as! u32) << shift) as! i32;
            v1 = ((v1 as! u32) << shift) as! i32;
        }
        if bps <= 3 {
            out_f32[i * 2] = v0 * scale;
            out_f32[i * 2 + 1] = v1 * scale;
        } else {
            out_f32[i * 2] = (v0 * (1.0 / 2147483648.0)) as f32;
            out_f32[i * 2 + 1] = (v1 * (1.0 / 2147483648.0)) as f32;
        }
    }
    blk.crc_acc = crc;
}

// Register-cached float32 reconstruction for lossless/hybrid float batches (`wv_finalize_batch_float`).
inline fn wv_reconstruct_float_local(
    src:     const u8[:],
    lim:     i64,
    bpos:    i64&,
    bbuf:    u64&,
    bcnt:    i32&,
    has_wvx: bool,
    ff:      u8,
    fs:      u32,
    max_exp: u32,
    raw_val: i32,
    out_f:   f32&,
) -> bool {
    if raw_val == 0 {
        if (ff & WV_FLT_ZEROS_SENT) != 0 && has_wvx {
            if bcnt == 0 {
                wv_refill_local(src, lim, bpos, bbuf, bcnt);
                guard bcnt > 0 else { return false; }
            }
            let b = bbuf & 1;
            bbuf >>= 1;
            bcnt -= 1;
            if b != 0 {
                if bcnt < 32 {
                    wv_refill_local(src, lim, bpos, bbuf, bcnt);
                    guard bcnt >= 32 else { return false; }
                }
                let mant = (bbuf & 0x7F_FFFF) as! u32;
                let exp = ((bbuf >> 23) & 0xFF) as! u32;
                let neg = ((bbuf >> 31) & 1) as! u32;
                bbuf >>= 32;
                bcnt -= 32;
                let bits = (neg << 31) | (exp << 23) | mant;
                out_f = if (bits & 0x7F80_0000) == 0x7F80_0000 { 0.0 } else { binary::f32_of_bits(bits) };
                return true;
            }
        }
        var neg: u32 = 0;
        if (ff & WV_FLT_NEG_ZEROS) != 0 && has_wvx {
            if bcnt == 0 {
                wv_refill_local(src, lim, bpos, bbuf, bcnt);
                guard bcnt > 0 else { return false; }
            }
            neg = (bbuf & 1) as! u32;
            bbuf >>= 1;
            bcnt -= 1;
        }
        out_f = binary::f32_of_bits(neg << 31);
        return true;
    }

    let neg: u32 = if raw_val < 0 { 1 } else { 0 };
    var mag: u32 = if raw_val < 0 { 0 - (raw_val as! u32) } else { raw_val as! u32 };

    if fs > 0 {
        mag <<= fs;
        let fill_mask: u32 = ((1 as u32) << fs) - 1;
        if (ff & WV_FLT_SHIFT_ONES) != 0 {
            mag |= fill_mask;
        } else if (ff & WV_FLT_SHIFT_SAME) != 0 {
            if (mag & ((1 as u32) << fs)) != 0 {
                mag |= fill_mask;
            }
        } else if (ff & WV_FLT_SHIFT_SENT) != 0 && has_wvx {
            let fsi = fs as! i32;
            if bcnt < fsi {
                wv_refill_local(src, lim, bpos, bbuf, bcnt);
                guard bcnt >= fsi else { return false; }
            }
            let mask: u64 = if fsi >= 32 { 0xFFFF_FFFF } else { ((1 as u64) << (fsi as! u64)) - 1 };
            mag |= (bbuf & mask) as! u32;
            bbuf >>= (fsi as! u64);
            bcnt -= fsi;
        }
    }

    if mag >= 0x0100_0000 {
        if (ff & WV_FLT_EXCEPTIONS) != 0 && has_wvx {
            if bcnt == 0 {
                wv_refill_local(src, lim, bpos, bbuf, bcnt);
                guard bcnt > 0 else { return false; }
            }
            bbuf >>= 1;
            bcnt -= 1;
        }
        out_f = 0.0;
        return true;
    }

    var exp: u32 = max_exp;
    if exp > 0 && mag > 0 && (mag & 0x0080_0000) == 0 {
        let lz:   i32 = (clz(mag) as! i32) - 40;
        let scnt: i32 = if lz > (exp as! i32) { exp as! i32 } else { lz };
        if scnt > 0 {
            exp -= scnt as! u32;
            let sh:        u32 = scnt as! u32;
            let fill_mask: u32 = ((1 as u32) << sh) - 1;
            if (ff & WV_FLT_SHIFT_ONES) != 0 {
                mag = (mag << sh) | fill_mask;
            } else if (ff & WV_FLT_SHIFT_SAME) != 0 {
                let fill: u32 = if (mag & 1) != 0 { fill_mask } else { 0 };
                mag = (mag << sh) | fill;
            } else {
                mag <<= sh;
            }
            if (ff & WV_FLT_SHIFT_SENT) != 0 && has_wvx {
                if bcnt < scnt {
                    wv_refill_local(src, lim, bpos, bbuf, bcnt);
                    guard bcnt >= scnt else { return false; }
                }
                let mask: u64 = if scnt >= 32 { 0xFFFF_FFFF } else { ((1 as u64) << (scnt as! u64)) - 1 };
                mag |= (bbuf & mask) as! u32;
                bbuf >>= (scnt as! u64);
                bcnt -= scnt;
            }
        }
    }

    let fbits = (neg << 31) | (exp << 23) | (mag & 0x007F_FFFF);
    out_f = if (fbits & 0x7F80_0000) == 0x7F80_0000 { 0.0 } else { binary::f32_of_bits(fbits) };
    return true;
}

// Finalizes joint-stereo unmix, CRC32, and float32 reconstruction for a batch (`n <= 256`).
fn wv_finalize_batch_float(
    blk:     WvBlockState&,
    src:     const u8[:],
    s0:      const i32[:],
    s1:      const i32[:],
    n:       i64,
    out_f32: f32[:],
) -> bool {
    let blk_ch: i64 = blk.hdr.block_channels;
    guard n >= 0 && n <= s0.len && n <= s1.len && blk_ch > 0 && n * blk_ch <= out_f32.len else { return false; }
    var crc = blk.crc_acc;
    let has_wvx = blk.has_wvx_bs;
    let ff = blk.flt_flags;
    let fs:      u32 = blk.flt_shift;
    let max_exp: u32 = blk.flt_max_exp;
    let lim = min(blk.brx.end_pos, src.len);
    var bpos = blk.brx.byte_pos;
    var bbuf = blk.brx.bit_buf;
    var bcnt = blk.brx.bit_count;
    defer {
        blk.brx.byte_pos = bpos;
        blk.brx.bit_buf = bbuf;
        blk.brx.bit_count = bcnt;
        blk.crc_acc = crc;
    }

    if blk.hdr.coded_channels == 1 {
        if blk_ch == 1 {
            guard n <= out_f32.len else { return false; }
            for i in n {
                let v0 = s0[i];
                crc = crc * 3 + (v0 as! u32);
                var f0: f32 = 0.0;
                guard wv_reconstruct_float_local(src, lim, bpos, bbuf, bcnt, has_wvx, ff, fs, max_exp, v0, f0) else {
                    return false;
                }
                out_f32[i] = f0;
            }
        } else if blk_ch == 2 {
            guard n * 2 <= out_f32.len else { return false; }
            for i in n {
                let v0 = s0[i];
                crc = crc * 3 + (v0 as! u32);
                var f0: f32 = 0.0;
                guard wv_reconstruct_float_local(src, lim, bpos, bbuf, bcnt, has_wvx, ff, fs, max_exp, v0, f0) else {
                    return false;
                }
                out_f32[i * 2] = f0;
                out_f32[i * 2 + 1] = f0;
            }
        }
        return true;
    }

    guard blk_ch == 2 && n * 2 <= out_f32.len else { return false; }
    let is_js = blk.hdr.is_joint_stereo;
    for i in n {
        var v0 = s0[i];
        var v1 = s1[i];
        if is_js {
            v1 = ((v1 as i64) - (v0 >> 1)) as! i32;
            v0 = ((v0 as i64) + v1) as! i32;
        }
        crc = crc * 3 + (v0 as! u32);
        crc = crc * 3 + (v1 as! u32);
        var f0: f32 = 0.0;
        var f1: f32 = 0.0;
        guard wv_reconstruct_float_local(src, lim, bpos, bbuf, bcnt, has_wvx, ff, fs, max_exp, v0, f0) else {
            return false;
        }
        guard wv_reconstruct_float_local(src, lim, bpos, bbuf, bcnt, has_wvx, ff, fs, max_exp, v1, f1) else {
            return false;
        }
        out_f32[i * 2] = f0;
        out_f32[i * 2 + 1] = f1;
    }
    return true;
}

fn wv_emit_samples_f32(dec: WavPackDecoder&, src: const u8[:], frames_to_do: i64, out_f32: f32[:]) -> CodecError {
    let total_ch: i64 = dec.channels;
    guard frames_to_do >= 0 && total_ch >= 1 && dec.num_blocks >= 0 && dec.num_blocks <= dec.blocks.len && out_f32.len >= frames_to_do * total_ch else {
        return CodecError.OutputBufferTooSmall;
    }

    if dec.num_blocks == 1 {
        let blk .= dec.blocks[0];
        if !blk.hdr.is_hybrid && !blk.hdr.is_int32 && blk.has_wv_bs {
            let blk_ch: i64 = blk.hdr.block_channels;
            if blk_ch == total_ch && (blk_ch == 1 || blk_ch == 2) {
                var s0:    i32[WV_BATCH_FRAMES] = [0; WV_BATCH_FRAMES];
                var s1:    i32[WV_BATCH_FRAMES] = [0; WV_BATCH_FRAMES];
                var done:  i64                  = 0;
                var s_idx: i64                  = dec.frame_sample_pos;
                while done < frames_to_do {
                    let chunk = min(WV_BATCH_FRAMES, frames_to_do - done);
                    guard wv_decode_words_batch_lossless(blk, src, chunk, s0[..], s1[..]) else {
                        return CodecError.CorruptedBitstream;
                    }
                    if blk.hdr.coded_channels == 1 {
                        wv_decorr_batch_mono(blk, s0[..], chunk, s_idx);
                    } else {
                        wv_decorr_batch_stereo(blk, s0[..], s1[..], chunk, s_idx);
                    }
                    let out_off = done * total_ch;
                    let out_end = out_off + chunk * total_ch;
                    guard out_off >= 0 && out_end >= out_off && out_end <= out_f32.len else {
                        return CodecError.OutputBufferTooSmall;
                    }
                    let out_sl = out_f32[out_off..out_end];
                    if blk.hdr.is_float {
                        guard wv_finalize_batch_float(blk, src, s0[..], s1[..], chunk, out_sl) else {
                            return CodecError.CorruptedBitstream;
                        }
                    } else {
                        wv_finalize_batch_f32(blk, s0[..], s1[..], chunk, out_sl);
                    }
                    s_idx += chunk;
                    done += chunk;
                }
                blk.sample_idx = s_idx;
                if s_idx == dec.frame_samples {
                    guard blk.crc_acc == blk.hdr.crc else {
                        return CodecError.ChecksumMismatch;
                    }
                }
                dec.frame_sample_pos += frames_to_do;
                return CodecError.None;
            }
        }
    }

    var ch_off: i64 = 0;
    let nblocks = dec.num_blocks;
    guard nblocks >= 0 && nblocks <= dec.blocks.len else { return CodecError.CorruptedBitstream; }
    for b in nblocks {
        let blk .= dec.blocks[b];
        let blk_ch: i64 = blk.hdr.block_channels;
        guard ch_off >= 0 && blk_ch >= 1 && blk_ch <= 2 && ch_off + blk_ch <= total_ch else {
            return CodecError.UnsupportedChannelLayout;
        }
        let bps = blk.hdr.bytes_per_samp;
        var s_idx = dec.frame_sample_pos;

        for f in frames_to_do {
            let s0, s1, serr = wv_step_block_raw(blk, src, s_idx);
            if !serr.ok() { return serr; }
            let out_base = f * total_ch + ch_off;

            if blk_ch == 2 {
                guard out_base >= 0 && out_base + 2 <= out_f32.len else {
                    return CodecError.OutputBufferTooSmall;
                }
                if blk.hdr.is_float {
                    let f0, ok0 = wv_reconstruct_float(blk, src, s0);
                    guard ok0 else { return CodecError.CorruptedBitstream; }
                    if blk.hdr.is_false_stereo {
                        out_f32[out_base] = f0;
                        out_f32[out_base + 1] = f0;
                    } else {
                        let f1, ok1 = wv_reconstruct_float(blk, src, s1);
                        guard ok1 else { return CodecError.CorruptedBitstream; }
                        out_f32[out_base] = f0;
                        out_f32[out_base + 1] = f1;
                    }
                } else {
                    let i0, ok0 = wv_reconstruct_int32(blk, src, s0);
                    guard ok0 else { return CodecError.CorruptedBitstream; }
                    let s0_f = wv_int32_to_f32(i0, bps);
                    if blk.hdr.is_false_stereo {
                        out_f32[out_base] = s0_f;
                        out_f32[out_base + 1] = s0_f;
                    } else {
                        let i1, ok1 = wv_reconstruct_int32(blk, src, s1);
                        guard ok1 else { return CodecError.CorruptedBitstream; }
                        out_f32[out_base] = s0_f;
                        out_f32[out_base + 1] = wv_int32_to_f32(i1, bps);
                    }
                }
            } else {
                guard out_base >= 0 && out_base < out_f32.len else {
                    return CodecError.OutputBufferTooSmall;
                }
                if blk.hdr.is_float {
                    let f0, ok0 = wv_reconstruct_float(blk, src, s0);
                    guard ok0 else { return CodecError.CorruptedBitstream; }
                    out_f32[out_base] = f0;
                } else {
                    let i0, ok0 = wv_reconstruct_int32(blk, src, s0);
                    guard ok0 else { return CodecError.CorruptedBitstream; }
                    out_f32[out_base] = wv_int32_to_f32(i0, bps);
                }
            }
            s_idx += 1;
        }

        blk.sample_idx = s_idx;
        if s_idx == dec.frame_samples {
            guard blk.crc_acc == blk.hdr.crc else {
                return CodecError.ChecksumMismatch;
            }
        }
        ch_off += blk_ch;
    }

    dec.frame_sample_pos += frames_to_do;
    return CodecError.None;
}

fn wv_emit_samples_i32(dec: WavPackDecoder&, src: const u8[:], frames_to_do: i64, out_i32: i32[:]) -> CodecError {
    let total_ch: i64 = dec.channels;
    guard out_i32.len >= frames_to_do * total_ch else {
        return CodecError.OutputBufferTooSmall;
    }

    var ch_off: i64 = 0;
    for b in dec.num_blocks {
        let blk .= dec.blocks[b];
        guard !blk.hdr.is_float else { return CodecError.UnsupportedFormat; }
        let blk_ch: i64 = blk.hdr.block_channels;
        var s_idx = dec.frame_sample_pos;

        for f in frames_to_do {
            let s0, s1, serr = wv_step_block_raw(blk, src, s_idx);
            if !serr.ok() { return serr; }
            let out_base = f * total_ch + ch_off;

            let i0, ok0 = wv_reconstruct_int32(blk, src, s0);
            guard ok0 else { return CodecError.CorruptedBitstream; }
            out_i32[out_base] = i0;
            if blk_ch == 2 {
                if blk.hdr.is_false_stereo {
                    out_i32[out_base + 1] = i0;
                } else {
                    let i1, ok1 = wv_reconstruct_int32(blk, src, s1);
                    guard ok1 else { return CodecError.CorruptedBitstream; }
                    out_i32[out_base + 1] = i1;
                }
            }
            s_idx += 1;
        }

        blk.sample_idx = s_idx;
        if s_idx == dec.frame_samples {
            guard blk.crc_acc == blk.hdr.crc else {
                return CodecError.ChecksumMismatch;
            }
        }
        ch_off += blk_ch;
    }

    dec.frame_sample_pos += frames_to_do;
    return CodecError.None;
}

// Initializes `dec` by inspecting the first WavPack block/frame in `src`.
// Rolls back cleanly on error.
//
// Example:
//   var dec = kometa_codec::WavPackDecoder { .. };
//   let err = dec.init(wv_bytes);
fn init(dec: WavPackDecoder&, src: const u8[:]) -> CodecError {
    dec.reset();
    var committed = false;
    defer if !committed {
        dec.reset();
    }

    var pos: i64 = 0;
    loop {
        guard pos >= 0 && pos < src.len else { return CodecError.NeedMoreInput; }
        if wv_is_trailing_tag(src[pos..]) {
            return CodecError.InvalidHeader;
        }
        let err = wv_prepare_frame(dec, src[pos..]);
        if !err.ok() { return err; }
        if dec.frame_samples > 0 {
            dec.in_frame = false;
            committed = true;
            return CodecError.None;
        }
        pos += dec.frame_bytes;
        dec.in_frame = false;
    }
}

// Decodes one complete WavPack frame (single block or >2-ch multi-block sequence) at `src[0..]`
// into interleaved normalized `f32` PCM samples in `out_f32`.
//
// Example:
//   let res = dec.decode_frame_f32(wv_bytes[off..], out_pcm);
fn decode_frame_f32(dec: WavPackDecoder&, src: const u8[:], out_f32: f32[:]) -> DecodeResult {
    if src.len == 0 {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }
    if wv_is_trailing_tag(src) {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }

    var committed = false;
    defer if !committed {
        dec.flush();
    }

    var off: i64 = 0;
    loop {
        if off >= src.len {
            return DecodeResult { bytes_consumed: off, frames_written: 0, err: CodecError.NeedMoreInput };
        }
        if wv_is_trailing_tag(src[off..]) {
            committed = true;
            return DecodeResult { bytes_consumed: off, frames_written: 0, err: CodecError.None };
        }
        let perr = wv_prepare_frame(dec, src[off..]);
        if !perr.ok() {
            return DecodeResult { err: perr };
        }
        if dec.frame_samples == 0 {
            off += dec.frame_bytes;
            dec.in_frame = false;
            continue;
        }
        let needed = dec.frame_samples * dec.channels;
        guard out_f32.len >= needed else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let eerr = wv_emit_samples_f32(dec, src[off..], dec.frame_samples, out_f32);
        if !eerr.ok() {
            return DecodeResult { err: eerr };
        }
        let f_written = dec.frame_samples;
        let consumed = off + dec.frame_bytes;
        dec.in_frame = false;
        committed = true;
        return DecodeResult {
            bytes_consumed: consumed,
            frames_written: f_written,
            err:            CodecError.None,
        };
    }
}

// Decodes one complete integer WavPack frame at `src[0..]` into bit-exact interleaved `i32` samples.
// Returns `CodecError.UnsupportedFormat` on IEEE float32 streams.
//
// Example:
//   let res = dec.decode_frame_i32(wv_bytes[off..], out_i32);
fn decode_frame_i32(dec: WavPackDecoder&, src: const u8[:], out_i32: i32[:]) -> DecodeResult {
    if src.len == 0 {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }
    if wv_is_trailing_tag(src) {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }

    var committed = false;
    defer if !committed {
        dec.flush();
    }

    var off: i64 = 0;
    loop {
        if off >= src.len {
            return DecodeResult { bytes_consumed: off, frames_written: 0, err: CodecError.NeedMoreInput };
        }
        if wv_is_trailing_tag(src[off..]) {
            committed = true;
            return DecodeResult { bytes_consumed: off, frames_written: 0, err: CodecError.None };
        }
        let perr = wv_prepare_frame(dec, src[off..]);
        if !perr.ok() {
            return DecodeResult { err: perr };
        }
        if dec.frame_samples == 0 {
            off += dec.frame_bytes;
            dec.in_frame = false;
            continue;
        }
        guard !dec.is_float else {
            return DecodeResult { err: CodecError.UnsupportedFormat };
        }
        let needed = dec.frame_samples * dec.channels;
        guard out_i32.len >= needed else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let eerr = wv_emit_samples_i32(dec, src[off..], dec.frame_samples, out_i32);
        if !eerr.ok() {
            return DecodeResult { err: eerr };
        }
        let f_written = dec.frame_samples;
        let consumed = off + dec.frame_bytes;
        dec.in_frame = false;
        committed = true;
        return DecodeResult {
            bytes_consumed: consumed,
            frames_written: f_written,
            err:            CodecError.None,
        };
    }
}

// Decodes up to `out_f32.len / channels` frames incrementally across arbitrary WavPack block sizes.
// Only advances `bytes_consumed` once an entire frame completes, so callers can safely slide `src`.
//
// Example:
//   let res = dec.decode_chunk(wv_bytes[off..], chunk_buf);
fn decode_chunk(dec: WavPackDecoder&, src: const u8[:], out_f32: f32[:]) -> DecodeResult {
    if src.len == 0 {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }
    if !dec.in_frame {
        if wv_is_trailing_tag(src) {
            return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
        }
        var off: i64 = 0;
        loop {
            if off < 0 || off >= src.len {
                return DecodeResult { bytes_consumed: off, frames_written: 0, err: CodecError.NeedMoreInput };
            }
            if wv_is_trailing_tag(src[off..]) {
                return DecodeResult { bytes_consumed: off, frames_written: 0, err: CodecError.None };
            }
            let perr = wv_prepare_frame(dec, src[off..]);
            if !perr.ok() {
                dec.flush();
                return DecodeResult { err: perr };
            }
            if dec.frame_samples == 0 {
                off += dec.frame_bytes;
                dec.in_frame = false;
                continue;
            }
            if off > 0 {
                // Skip leading metadata-only blocks before starting sample output.
                dec.in_frame = false;
                return DecodeResult { bytes_consumed: off, frames_written: 0, err: CodecError.None };
            }
            break;
        }
    }

    let ch: i64 = dec.channels;
    guard ch > 0 else {
        dec.flush();
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    let cap_frames = out_f32.len / ch;
    guard cap_frames > 0 else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    let rem = dec.frame_samples - dec.frame_sample_pos;
    let take = if rem < cap_frames { rem } else { cap_frames };
    let eerr = wv_emit_samples_f32(dec, src, take, out_f32);
    if !eerr.ok() {
        dec.flush();
        return DecodeResult { err: eerr };
    }

    var consumed: i64 = 0;
    if dec.frame_sample_pos >= dec.frame_samples {
        consumed = dec.frame_bytes;
        dec.in_frame = false;
    }
    return DecodeResult {
        bytes_consumed: consumed,
        frames_written: take,
        err:            CodecError.None,
    };
}

// Seeks inside `src` to the WavPack frame containing 0-based `target_frame` using `block_index` bisection
// and frame-header verification. Returns `(frame_byte_offset, frame_start_sample, err)`.
//
// Example:
//   let off, landed, err = dec.seek_to_frame(wv_bytes, 4800);
fn seek_to_frame(dec: WavPackDecoder&, src: const u8[:], target_frame: u64) -> i64, u64, CodecError {
    guard src.len >= WV_HEADER_BYTES else { return 0, 0, CodecError.NeedMoreInput; }
    if target_frame == 0 {
        dec.flush();
        return 0, 0, CodecError.None;
    }

    var lo:       i64 = 0;
    var hi:       i64 = src.len;
    var best_off: i64 = 0;

    while hi - lo > 16384 {
        let mid = lo + ((hi - lo) >> 1);
        let sync_off, hdr, ok = wv_find_sync(src, mid);
        if !ok || sync_off >= hi {
            hi = mid;
            continue;
        }
        var init_off = sync_off;
        var init_hdr = hdr;
        if !init_hdr.is_initial {
            var scan_off = sync_off + hdr.block_bytes;
            var found_init = false;
            while scan_off + WV_HEADER_BYTES <= hi {
                let nhdr, nerr = wv_parse_block_header(src[scan_off..]);
                if !nerr.ok() { break; }
                if nhdr.is_initial {
                    init_off = scan_off;
                    init_hdr = nhdr;
                    found_init = true;
                    break;
                }
                scan_off += nhdr.block_bytes;
            }
            if !found_init {
                hi = mid;
                continue;
            }
        }
        if init_hdr.block_index <= target_frame {
            best_off = init_off;
            lo = init_off + init_hdr.block_bytes;
        } else {
            hi = init_off;
        }
    }

    var pos = best_off;
    while pos + WV_HEADER_BYTES <= src.len {
        if wv_is_trailing_tag(src[pos..]) {
            break;
        }
        let hdr, herr = wv_parse_block_header(src[pos..]);
        if !herr.ok() {
            let next_off, _, found = wv_find_sync(src, pos + 1);
            if !found { break; }
            pos = next_off;
            continue;
        }
        if !hdr.is_initial || hdr.block_samples == 0 {
            pos += hdr.block_bytes;
            continue;
        }
        let fend = hdr.block_index + hdr.block_samples;
        if fend > target_frame {
            dec.flush();
            return pos, hdr.block_index, CodecError.None;
        }
        var fbytes = hdr.block_bytes;
        var cur_off = pos + hdr.block_bytes;
        var cur_final = hdr.is_final;
        while !cur_final && cur_off + WV_HEADER_BYTES <= src.len {
            let chdr, cherr = wv_parse_block_header(src[cur_off..]);
            if !cherr.ok() { break; }
            fbytes += chdr.block_bytes;
            cur_off += chdr.block_bytes;
            cur_final = chdr.is_final;
        }
        pos += fbytes;
    }

    dec.flush();
    return src.len, target_frame, CodecError.None;
}
