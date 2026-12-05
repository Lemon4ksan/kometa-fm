// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose RFC 9639 FLAC streamable-subset decoder (mono & stereo, <= 4608 samples/block).
// Zero heap allocations, zero C shims, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;
import .types;
import .bitreader;

// ---- rfc 9639 constants & compile-time lookup tables -----------------------

const FLAC_MAX_BLOCK_SIZE:  i64 = 4608;
const FLAC_MAX_CHANNELS:    i64 = 2;
const FLAC_MAX_LPC_ORDER:   i64 = 32;
const FLAC_MIN_BITS_SAMPLE: u8  = 4;
const FLAC_MAX_BITS_SAMPLE: u8  = 32;

const FLAC_META_STREAMINFO:     u8 = 0;
const FLAC_META_PADDING:        u8 = 1;
const FLAC_META_APPLICATION:    u8 = 2;
const FLAC_META_SEEKTABLE:      u8 = 3;
const FLAC_META_VORBIS_COMMENT: u8 = 4;
const FLAC_META_CUESHEET:       u8 = 5;
const FLAC_META_PICTURE:        u8 = 6;
const FLAC_META_INVALID:        u8 = 127;

const FLAC_CHAN_MONO:       u8 = 0;
const FLAC_CHAN_STEREO:     u8 = 1;
const FLAC_CHAN_LEFT_SIDE:  u8 = 8;
const FLAC_CHAN_RIGHT_SIDE: u8 = 9;
const FLAC_CHAN_MID_SIDE:   u8 = 10;

// Standard frame-header sample rates (RFC 9639 Table 14, codes 0..11).
const FLAC_SAMPLE_RATE_TABLE: u32[12] = [
    0, 88200, 176400, 192000, 8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000,
];

// CRC-8 lookup table: polynomial 0x07 (x^8 + x^2 + x^1 + 1), MSB-first, init 0x00.
const FLAC_CRC8_TABLE: u8[256] = [
    0x00, 0x07, 0x0E, 0x09, 0x1C, 0x1B, 0x12, 0x15, 0x38, 0x3F, 0x36, 0x31, 0x24, 0x23, 0x2A, 0x2D,
    0x70, 0x77, 0x7E, 0x79, 0x6C, 0x6B, 0x62, 0x65, 0x48, 0x4F, 0x46, 0x41, 0x54, 0x53, 0x5A, 0x5D,
    0xE0, 0xE7, 0xEE, 0xE9, 0xFC, 0xFB, 0xF2, 0xF5, 0xD8, 0xDF, 0xD6, 0xD1, 0xC4, 0xC3, 0xCA, 0xCD,
    0x90, 0x97, 0x9E, 0x99, 0x8C, 0x8B, 0x82, 0x85, 0xA8, 0xAF, 0xA6, 0xA1, 0xB4, 0xB3, 0xBA, 0xBD,
    0xC7, 0xC0, 0xC9, 0xCE, 0xDB, 0xDC, 0xD5, 0xD2, 0xFF, 0xF8, 0xF1, 0xF6, 0xE3, 0xE4, 0xED, 0xEA,
    0xB7, 0xB0, 0xB9, 0xBE, 0xAB, 0xAC, 0xA5, 0xA2, 0x8F, 0x88, 0x81, 0x86, 0x93, 0x94, 0x9D, 0x9A,
    0x27, 0x20, 0x29, 0x2E, 0x3B, 0x3C, 0x35, 0x32, 0x1F, 0x18, 0x11, 0x16, 0x03, 0x04, 0x0D, 0x0A,
    0x57, 0x50, 0x59, 0x5E, 0x4B, 0x4C, 0x45, 0x42, 0x6F, 0x68, 0x61, 0x66, 0x73, 0x74, 0x7D, 0x7A,
    0x89, 0x8E, 0x87, 0x80, 0x95, 0x92, 0x9B, 0x9C, 0xB1, 0xB6, 0xBF, 0xB8, 0xAD, 0xAA, 0xA3, 0xA4,
    0xF9, 0xFE, 0xF7, 0xF0, 0xE5, 0xE2, 0xEB, 0xEC, 0xC1, 0xC6, 0xCF, 0xC8, 0xDD, 0xDA, 0xD3, 0xD4,
    0x69, 0x6E, 0x67, 0x60, 0x75, 0x72, 0x7B, 0x7C, 0x51, 0x56, 0x5F, 0x58, 0x4D, 0x4A, 0x43, 0x44,
    0x19, 0x1E, 0x17, 0x10, 0x05, 0x02, 0x0B, 0x0C, 0x21, 0x26, 0x2F, 0x28, 0x3D, 0x3A, 0x33, 0x34,
    0x4E, 0x49, 0x40, 0x47, 0x52, 0x55, 0x5C, 0x5B, 0x76, 0x71, 0x78, 0x7F, 0x6A, 0x6D, 0x64, 0x63,
    0x3E, 0x39, 0x30, 0x37, 0x22, 0x25, 0x2C, 0x2B, 0x06, 0x01, 0x08, 0x0F, 0x1A, 0x1D, 0x14, 0x13,
    0xAE, 0xA9, 0xA0, 0xA7, 0xB2, 0xB5, 0xBC, 0xBB, 0x96, 0x91, 0x98, 0x9F, 0x8A, 0x8D, 0x84, 0x83,
    0xDE, 0xD9, 0xD0, 0xD7, 0xC2, 0xC5, 0xCC, 0xCB, 0xE6, 0xE1, 0xE8, 0xEF, 0xFA, 0xFD, 0xF4, 0xF3,
];

// CRC-16 lookup table: polynomial 0x8005 (x^16 + x^15 + x^2 + 1), MSB-first, init 0x0000.
const FLAC_CRC16_TABLE: u16[256] = [
    0x0000, 0x8005, 0x800F, 0x000A, 0x801B, 0x001E, 0x0014, 0x8011,
    0x8033, 0x0036, 0x003C, 0x8039, 0x0028, 0x802D, 0x8027, 0x0022,
    0x8063, 0x0066, 0x006C, 0x8069, 0x0078, 0x807D, 0x8077, 0x0072,
    0x0050, 0x8055, 0x805F, 0x005A, 0x804B, 0x004E, 0x0044, 0x8041,
    0x80C3, 0x00C6, 0x00CC, 0x80C9, 0x00D8, 0x80DD, 0x80D7, 0x00D2,
    0x00F0, 0x80F5, 0x80FF, 0x00FA, 0x80EB, 0x00EE, 0x00E4, 0x80E1,
    0x00A0, 0x80A5, 0x80AF, 0x00AA, 0x80BB, 0x00BE, 0x00B4, 0x80B1,
    0x8093, 0x0096, 0x009C, 0x8099, 0x0088, 0x808D, 0x8087, 0x0082,
    0x8183, 0x0186, 0x018C, 0x8189, 0x0198, 0x819D, 0x8197, 0x0192,
    0x01B0, 0x81B5, 0x81BF, 0x01BA, 0x81AB, 0x01AE, 0x01A4, 0x81A1,
    0x01E0, 0x81E5, 0x81EF, 0x01EA, 0x81FB, 0x01FE, 0x01F4, 0x81F1,
    0x81D3, 0x01D6, 0x01DC, 0x81D9, 0x01C8, 0x81CD, 0x81C7, 0x01C2,
    0x0140, 0x8145, 0x814F, 0x014A, 0x815B, 0x015E, 0x0154, 0x8151,
    0x8173, 0x0176, 0x017C, 0x8179, 0x0168, 0x816D, 0x8167, 0x0162,
    0x8123, 0x0126, 0x012C, 0x8129, 0x0138, 0x813D, 0x8137, 0x0132,
    0x0110, 0x8115, 0x811F, 0x011A, 0x810B, 0x010E, 0x0104, 0x8101,
    0x8303, 0x0306, 0x030C, 0x8309, 0x0318, 0x831D, 0x8317, 0x0312,
    0x0330, 0x8335, 0x833F, 0x033A, 0x832B, 0x032E, 0x0324, 0x8321,
    0x0360, 0x8365, 0x836F, 0x036A, 0x837B, 0x037E, 0x0374, 0x8371,
    0x8353, 0x0356, 0x035C, 0x8359, 0x0348, 0x834D, 0x8347, 0x8342,
    0x03C0, 0x83C5, 0x83CF, 0x03CA, 0x83DB, 0x03DE, 0x03D4, 0x83D1,
    0x83F3, 0x03F6, 0x03FC, 0x83F9, 0x03E8, 0x83ED, 0x83E7, 0x03E2,
    0x83A3, 0x03A6, 0x03AC, 0x83A9, 0x03B8, 0x83BD, 0x83B7, 0x03B2,
    0x0390, 0x8395, 0x839F, 0x039A, 0x838B, 0x038E, 0x0384, 0x8381,
    0x0280, 0x8285, 0x828F, 0x028A, 0x829B, 0x029E, 0x0294, 0x8291,
    0x82B3, 0x02B6, 0x02BC, 0x82B9, 0x02A8, 0x82AD, 0x82A7, 0x02A2,
    0x82E3, 0x02E6, 0x02EC, 0x82E9, 0x02F8, 0x82FD, 0x82F7, 0x02F2,
    0x02D0, 0x82D5, 0x82DF, 0x02DA, 0x82CB, 0x02CE, 0x02C4, 0x82C1,
    0x8243, 0x0246, 0x024C, 0x8249, 0x0258, 0x825D, 0x8257, 0x0252,
    0x0270, 0x8275, 0x827F, 0x027A, 0x826B, 0x026E, 0x0264, 0x8261,
    0x0220, 0x8225, 0x822F, 0x022A, 0x823B, 0x023E, 0x0234, 0x8231,
    0x8213, 0x0216, 0x021C, 0x8219, 0x0208, 0x820D, 0x8207, 0x0202,
];

// ---- checksums (rfc 9639 sections 9.1.8 & 9.3) -----------------------------

// Computes RFC 9639 FLAC frame-header CRC-8 (polynomial 0x07, MSB-first, init 0x00).
//
// Example:
//   flac_crc8("123456789") == 0xF4
checkfree fn flac_crc8(data: const u8[:]) -> u8 {
    var crc: u8 = 0;
    for i in 0..data.len {
        let idx: u8 = crc ^ data[i];
        crc = FLAC_CRC8_TABLE[idx];
    }
    return crc;
}

// Computes RFC 9639 FLAC frame-footer CRC-16 (polynomial 0x8005, MSB-first, init 0x0000).
//
// Example:
//   flac_crc16("123456789") == 0xFEE8
checkfree fn flac_crc16(data: const u8[:]) -> u16 {
    var crc: u16 = 0;
    for i in 0..data.len {
        let hi:  u8 = (crc >> 8) as! u8;
        let idx: u8 = hi ^ data[i];
        crc = (crc << 8) ^ FLAC_CRC16_TABLE[idx];
    }
    return crc;
}

// ---- decoder types ---------------------------------------------------------

// Parsed `STREAMINFO` metadata block (RFC 9639 Section 8.2).
struct FlacStreamInfo {
    min_block_size:  u16 = 0,
    max_block_size:  u16 = 0,
    min_frame_size:  u32 = 0,
    max_frame_size:  u32 = 0,
    sample_rate:     u32 = 0,
    channels:        u8  = 0,
    bits_per_sample: u8  = 0,
    total_samples:   u64 = 0,
}

// Parsed FLAC audio frame header (RFC 9639 Section 9.1).
struct FlacFrameHeader {
    variable_block_size: bool = false,
    block_size:          i64  = 0,
    sample_rate:         u32  = 0,
    channel_assignment:  u8   = 0,
    channels:            u8   = 0,
    bits_per_sample:     u8   = 0,
    frame_or_sample_num: u64  = 0,
    header_len:          i64  = 0,
}

// Zero-heap inline FLAC streamable-subset decoder (mono & stereo, <= 4608 samples/block).
struct FlacDecoder {
    stream_info:     FlacStreamInfo = FlacStreamInfo { .. },
    has_stream_info: bool           = false,
    ch0:             i32[4608]      = [0; 4608],
    ch1:             i32[4608]      = [0; 4608],
}

// Converts `FlacStreamInfo` into the shared `AudioStreamInfo` contract.
inline fn flac_stream_info_to_audio(info: const FlacStreamInfo&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.Flac,
        sample_rate:     info.sample_rate,
        channels:        info.channels,
        bits_per_sample: info.bits_per_sample,
        total_frames:    info.total_samples,
    };
}

// ---- metadata parser (rfc 9639 section 8) ----------------------------------

// Parses the `"fLaC"` stream marker, mandatory `STREAMINFO` block, and any trailing
// metadata blocks (`PADDING`, `APPLICATION`, `SEEKTABLE`, `VORBIS_COMMENT`, `CUESHEET`,
// `PICTURE`), returning the byte offset of the first audio frame.
//
// Example:
//   var dec = FlacDecoder { .. };
//   let first_frame_off, err = flac_parse_stream_header(file_bytes, dec);
fn flac_parse_stream_header(src: const u8[:], dec: FlacDecoder&) -> i64, CodecError {
    guard src.len >= 4 else { return 0, CodecError.NeedMoreInput; }
    guard src[0] == 'f' && src[1] == 'L' && src[2] == 'a' && src[3] == 'C' else {
        return 0, CodecError.InvalidMagic;
    }

    var pos: i64 = 4;
    var is_last = false;
    var first_block = true;
    var got_streaminfo = false;

    while !is_last {
        guard pos + 4 <= src.len else { return 0, CodecError.NeedMoreInput; }
        let hdr0 = src[pos];
        is_last = (hdr0 & 0x80) != 0;
        let block_type: u8 = hdr0 & 0x7F;
        guard block_type != FLAC_META_INVALID else { return 0, CodecError.ReservedField; }

        let b1:        i64 = src[pos + 1];
        let b2:        i64 = src[pos + 2];
        let b3:        i64 = src[pos + 3];
        let block_len: i64 = (b1 << 16) | (b2 << 8) | b3;
        pos += 4;

        guard pos + block_len <= src.len else { return 0, CodecError.NeedMoreInput; }

        if first_block {
            guard block_type == FLAC_META_STREAMINFO else { return 0, CodecError.InvalidHeader; }
            first_block = false;
        } else if block_type == FLAC_META_STREAMINFO {
            return 0, CodecError.InvalidHeader;
        }

        if block_type == FLAC_META_STREAMINFO {
            guard block_len == 34 else { return 0, CodecError.InvalidHeader; }

            let min_bs = codec_read_be_u16(src, pos);
            let max_bs = codec_read_be_u16(src, pos + 2);
            let min_fs: u32 = ((src[pos + 4] as u32) << 16)
                | ((src[pos + 5] as u32) << 8)
                | (src[pos + 6]);
            let max_fs: u32 = ((src[pos + 7] as u32) << 16)
                | ((src[pos + 8] as u32) << 8)
                | src[pos + 9];

            let sr_b0:       u32 = src[pos + 10];
            let sr_b1:       u32 = src[pos + 11];
            let sr_b2:       u32 = src[pos + 12];
            let sample_rate: u32 = (sr_b0 << 12) | (sr_b1 << 4) | (sr_b2 >> 4);

            let ch_byte = src[pos + 12];
            let bps_byte = src[pos + 13];
            let channels:        u8 = ((ch_byte >> 1) & 0x07) + 1;
            let bits_per_sample: u8 = (((ch_byte & 0x01) << 4) | (bps_byte >> 4)) + 1;

            let total_hi:      u64 = bps_byte & 0x0F;
            let total_lo:      u64 = codec_read_be_u32(src, pos + 14);
            let total_samples: u64 = (total_hi << 32) | total_lo;

            guard min_bs >= 16 && max_bs >= 16 && min_bs <= max_bs else {
                return 0, CodecError.InvalidHeader;
            }
            guard max_bs <= FLAC_MAX_BLOCK_SIZE else {
                return 0, CodecError.UnsupportedBlockSize;
            }
            guard sample_rate > 0 && sample_rate <= 655350 else {
                return 0, CodecError.UnsupportedSampleRate;
            }
            guard channels >= 1 && channels <= FLAC_MAX_CHANNELS else {
                return 0, CodecError.UnsupportedChannelLayout;
            }
            guard bits_per_sample >= FLAC_MIN_BITS_SAMPLE && bits_per_sample <= FLAC_MAX_BITS_SAMPLE else {
                return 0, CodecError.UnsupportedBitDepth;
            }

            dec.stream_info = FlacStreamInfo {
                min_block_size:  min_bs,
                max_block_size:  max_bs,
                min_frame_size:  min_fs,
                max_frame_size:  max_fs,
                sample_rate:     sample_rate,
                channels:        channels,
                bits_per_sample: bits_per_sample,
                total_samples:   total_samples,
            };
            dec.has_stream_info = true;
            got_streaminfo = true;
        }

        pos += block_len;
    }

    guard got_streaminfo else { return 0, CodecError.InvalidHeader; }
    return pos, CodecError.None;
}

// ---- frame header parser (rfc 9639 section 9.1) ----------------------------

// Decodes a 1..7 byte UTF-8-like coded frame or sample number (RFC 9639 Section 9.1.5).
fn flac_read_utf8_number(src: const u8[:], pos: i64, max_bytes: i64) -> u64, i64, CodecError {
    guard pos >= 0 && pos < src.len else { return 0, 0, CodecError.NeedMoreInput; }
    let b0 = src[pos];

    if (b0 & 0x80) == 0 {
        return b0, 1, CodecError.None;
    }

    var byte_len: i64 = 0;
    var val:      u64 = 0;
    if (b0 & 0xE0) == 0xC0 {
        byte_len = 2;
        val = b0 & 0x1F;
    } else if (b0 & 0xF0) == 0xE0 {
        byte_len = 3;
        val = b0 & 0x0F;
    } else if (b0 & 0xF8) == 0xF0 {
        byte_len = 4;
        val = b0 & 0x07;
    } else if (b0 & 0xFC) == 0xF8 {
        byte_len = 5;
        val = b0 & 0x03;
    } else if (b0 & 0xFE) == 0xFC {
        byte_len = 6;
        val = b0 & 0x01;
    } else if b0 == 0xFE {
        byte_len = 7;
        val = 0;
    } else {
        return 0, 0, CodecError.InvalidHeader;
    }

    guard byte_len <= max_bytes else { return 0, 0, CodecError.InvalidHeader; }
    guard pos + byte_len <= src.len else { return 0, 0, CodecError.NeedMoreInput; }

    for k in 1..byte_len {
        let c = src[pos + k];
        guard (c & 0xC0) == 0x80 else { return 0, 0, CodecError.InvalidHeader; }
        val = (val << 6) | (c & 0x3F);
    }

    return val, byte_len, CodecError.None;
}

// Parses and CRC-8-verifies one FLAC frame header (RFC 9639 Section 9.1).
//
// Example:
//   let hdr, err = flac_parse_frame_header(dec, frame_bytes);
fn flac_parse_frame_header(dec: const FlacDecoder&, frame_src: const u8[:]) -> FlacFrameHeader, CodecError {
    guard frame_src.len >= 6 else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }

    let b0 = frame_src[0];
    let b1 = frame_src[1];
    guard b0 == 0xFF && (b1 & 0xFC) == 0xF8 else {
        return FlacFrameHeader { .. }, CodecError.InvalidMagic;
    }
    guard (b1 & 0x02) == 0 else {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    }
    let variable_block_size = (b1 & 0x01) != 0;

    let b2 = frame_src[2];
    let b3 = frame_src[3];
    guard (b3 & 0x01) == 0 else {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    }

    let bs_code:   u8 = b2 >> 4;
    let sr_code:   u8 = b2 & 0x0F;
    let ch_assign: u8 = b3 >> 4;
    let ss_code:   u8 = (b3 >> 1) & 0x07;

    var block_size: i64 = 0;
    if bs_code == 0 {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    } else if bs_code == 1 {
        block_size = 192;
    } else if bs_code >= 2 && bs_code <= 5 {
        block_size = 576 << (bs_code - 2);
    } else if bs_code >= 8 {
        block_size = 256 << (bs_code - 8);
    }

    var sample_rate: u32 = 0;
    if sr_code == 15 {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    } else if sr_code == 0 {
        guard dec.has_stream_info && dec.stream_info.sample_rate > 0 else {
            return FlacFrameHeader { .. }, CodecError.UnsupportedSampleRate;
        }
        sample_rate = dec.stream_info.sample_rate;
    } else if sr_code <= 11 {
        sample_rate = FLAC_SAMPLE_RATE_TABLE[sr_code];
    }

    var channels: u8 = 0;
    if ch_assign == FLAC_CHAN_MONO {
        channels = 1;
    } else if ch_assign == FLAC_CHAN_STEREO
        || ch_assign == FLAC_CHAN_LEFT_SIDE
        || ch_assign == FLAC_CHAN_RIGHT_SIDE
        || ch_assign == FLAC_CHAN_MID_SIDE {
        channels = 2;
    } else {
        return FlacFrameHeader { .. }, CodecError.UnsupportedChannelLayout;
    }

    var bits_per_sample: u8 = 0;
    if ss_code == 0 {
        guard dec.has_stream_info
            && dec.stream_info.bits_per_sample >= FLAC_MIN_BITS_SAMPLE
            && dec.stream_info.bits_per_sample <= FLAC_MAX_BITS_SAMPLE else {
            return FlacFrameHeader { .. }, CodecError.UnsupportedBitDepth;
        }
        bits_per_sample = dec.stream_info.bits_per_sample;
    } else if ss_code == 1 {
        bits_per_sample = 8;
    } else if ss_code == 2 {
        bits_per_sample = 12;
    } else if ss_code == 4 {
        bits_per_sample = 16;
    } else if ss_code == 5 {
        bits_per_sample = 20;
    } else if ss_code == 6 {
        bits_per_sample = 24;
    } else {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    }

    var pos: i64 = 4;
    let max_utf8: i64 = if variable_block_size { 7 } else { 6 };
    let num, num_len, num_err = flac_read_utf8_number(frame_src, pos, max_utf8);
    guard codec_ok(num_err) else { return FlacFrameHeader { .. }, num_err; }
    pos += num_len;

    if bs_code == 6 {
        guard pos + 1 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        block_size = (frame_src[pos] as i64) + 1;
        pos += 1;
    } else if bs_code == 7 {
        guard pos + 2 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        let raw_bs = codec_read_be_u16(frame_src, pos);
        guard raw_bs != 0xFFFF else { return FlacFrameHeader { .. }, CodecError.UnsupportedBlockSize; }
        block_size = (raw_bs as i64) + 1;
        pos += 2;
    }

    guard block_size >= 1 && block_size <= FLAC_MAX_BLOCK_SIZE else {
        return FlacFrameHeader { .. }, CodecError.UnsupportedBlockSize;
    }

    if sr_code == 12 {
        guard pos + 1 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        sample_rate = (frame_src[pos] as u32) * 1000;
        pos += 1;
    } else if sr_code == 13 {
        guard pos + 2 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        sample_rate = codec_read_be_u16(frame_src, pos);
        pos += 2;
    } else if sr_code == 14 {
        guard pos + 2 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        sample_rate = (codec_read_be_u16(frame_src, pos) as u32) * 10;
        pos += 2;
    }

    guard sample_rate > 0 else { return FlacFrameHeader { .. }, CodecError.UnsupportedSampleRate; }

    guard pos + 1 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
    let expected_crc8 = frame_src[pos];
    let actual_crc8 = flac_crc8(frame_src[0..pos]);
    guard actual_crc8 == expected_crc8 else {
        return FlacFrameHeader { .. }, CodecError.ChecksumMismatch;
    }
    pos += 1;

    return FlacFrameHeader {
        variable_block_size: variable_block_size,
        block_size:          block_size,
        sample_rate:         sample_rate,
        channel_assignment:  ch_assign,
        channels:            channels,
        bits_per_sample:     bits_per_sample,
        frame_or_sample_num: num,
        header_len:          pos,
    }, CodecError.None;
}

// ---- checkfree sample reconstruction kernels -------------------------------

// Fills `out[0..block_size]` with a constant sample value.
checkfree fn flac_fill_constant(out: i32[:], block_size: i64, value: i32) {
    guard block_size >= 0 && block_size <= out.len else { return; }
    for i in 0..block_size {
        out[i] = value;
    }
}

// Restores FIXED-predictor subframes of order 1..4 in-place using exact `i64` arithmetic.
checkfree fn flac_restore_fixed(out: i32[:], block_size: i64, order: i64) {
    guard order >= 1 && order <= 4 && block_size >= order && block_size <= out.len else {
        return;
    }
    if order == 1 {
        for i in 1..block_size {
            let s = (out[i] as i64) + out[i - 1];
            out[i] = s as! i32;
        }
    } else if order == 2 {
        for i in 2..block_size {
            let s = (out[i] as i64) + 2 * out[i - 1] - out[i - 2];
            out[i] = s as! i32;
        }
    } else if order == 3 {
        for i in 3..block_size {
            let s = out[i]
                + 3 * (out[i - 1] as i64)
                - 3 * (out[i - 2] as i64)
                + out[i - 3];
            out[i] = s as! i32;
        }
    } else {
        for i in 4..block_size {
            let s = out[i]
                + 4 * (out[i - 1] as i64)
                - 6 * (out[i - 2] as i64)
                + 4 * (out[i - 3] as i64)
                - out[i - 4];
            out[i] = s as! i32;
        }
    }
}

// Restores LPC-predictor subframes of order 1..32 in-place using a 64-bit accumulator
// so 24-bit samples and 15-bit QLP coefficients never overflow.
checkfree fn flac_restore_lpc(
    out:        i32[:],
    block_size: i64,
    coefs:      const i32[32]&,
    order:      i64,
    qlp_shift:  i32,
) {
    guard order >= 1 && order <= FLAC_MAX_LPC_ORDER && block_size >= order && block_size <= out.len
        && qlp_shift >= 0 && qlp_shift <= 31 else {
        return;
    }
    let shift: i64 = qlp_shift;
    for i in order..block_size {
        var sum: i64 = 0;
        for j in 0..order {
            let prev_idx = i - 1 - j;
            if prev_idx >= 0 && prev_idx < out.len {
                sum += (coefs[j] as i64) * out[prev_idx];
            }
        }
        let pred:   i64 = sum >> shift;
        let sample: i64 = out[i] + pred;
        out[i] = sample as! i32;
    }
}

// Shifts every sample in `out[0..block_size]` left by `wasted` bits (RFC 9639 Section 9.2).
checkfree fn flac_apply_wasted_bits(out: i32[:], block_size: i64, wasted: i32) {
    guard block_size >= 0 && block_size <= out.len && wasted > 0 && wasted < 32 else {
        return;
    }
    let shift: u64 = wasted as! u64;
    for i in 0..block_size {
        let bits: u64 = out[i] as! u64;
        out[i] = ((bits << shift) as! i64) as! i32;
    }
}

// Applies exact lossless stereo decorrelation for LeftSide, RightSide, and MidSide frames.
checkfree fn flac_decorrelate_stereo(
    ch0:                i32[:],
    ch1:                i32[:],
    block_size:         i64,
    channel_assignment: u8,
) {
    guard block_size >= 0 && block_size <= ch0.len && block_size <= ch1.len else { return; }
    if channel_assignment == FLAC_CHAN_LEFT_SIDE {
        for i in 0..block_size {
            let left: i64 = ch0[i];
            let side: i64 = ch1[i];
            ch1[i] = (left - side) as! i32;
        }
    } else if channel_assignment == FLAC_CHAN_RIGHT_SIDE {
        for i in 0..block_size {
            let side:  i64 = ch0[i];
            let right: i64 = ch1[i];
            ch0[i] = (right + side) as! i32;
        }
    } else if channel_assignment == FLAC_CHAN_MID_SIDE {
        for i in 0..block_size {
            let mid:   i64 = ch0[i];
            let side:  i64 = ch1[i];
            let mid64: i64 = (mid << 1) | (side & 1);
            ch0[i] = ((mid64 + side) >> 1) as! i32;
            ch1[i] = ((mid64 - side) >> 1) as! i32;
        }
    }
}

// Interleaves decoded channel buffers into caller-owned `i32` PCM output.
checkfree fn flac_interleave_i32(
    ch0:        const i32[:],
    ch1:        const i32[:],
    channels:   u8,
    block_size: i64,
    out_i32:    i32[:],
) {
    if channels == 1 {
        guard block_size >= 0 && block_size <= ch0.len && block_size <= out_i32.len else {
            return;
        }
        for i in 0..block_size {
            out_i32[i] = ch0[i];
        }
    } else if channels == 2 {
        guard block_size >= 0 && block_size <= ch0.len && block_size <= ch1.len
            && block_size * 2 <= out_i32.len else {
            return;
        }
        for i in 0..block_size {
            let base = i * 2;
            if base >= 0 && base + 1 < out_i32.len {
                out_i32[base] = ch0[i];
                out_i32[base + 1] = ch1[i];
            }
        }
    }
}

// Interleaves and normalizes decoded channel buffers into `f32` PCM in `[-1.0, 1.0)`.
checkfree fn flac_interleave_f32(
    ch0:             const i32[:],
    ch1:             const i32[:],
    channels:        u8,
    block_size:      i64,
    bits_per_sample: u8,
    out_f32:         f32[:],
) {
    guard bits_per_sample >= FLAC_MIN_BITS_SAMPLE && bits_per_sample <= FLAC_MAX_BITS_SAMPLE else {
        return;
    }
    let scale: f64 = 1.0 / (1 << (bits_per_sample - 1));
    if channels == 1 {
        guard block_size >= 0 && block_size <= ch0.len && block_size <= out_f32.len else {
            return;
        }
        for i in 0..block_size {
            out_f32[i] = (ch0[i] * scale) as f32;
        }
    } else if channels == 2 {
        guard block_size >= 0 && block_size <= ch0.len && block_size <= ch1.len
            && block_size * 2 <= out_f32.len else {
            return;
        }
        for i in 0..block_size {
            let base = i * 2;
            if base >= 0 && base + 1 < out_f32.len {
                out_f32[base] = (ch0[i] * scale) as f32;
                out_f32[base + 1] = (ch1[i] * scale) as f32;
            }
        }
    }
}

// ---- rice residual & subframe decoders (rfc 9639 section 9.2) --------------

// Decodes partitioned Rice residuals (coding methods 0 and 1, including escape partitions)
// into `out[predictor_order..block_size]`.
fn flac_decode_residual(
    r:               BitReader&,
    src:             const u8[:],
    out:             i32[:],
    block_size:      i64,
    predictor_order: i64,
) -> CodecError {
    let method, ok_m = br_read_u32(r, src, 2);
    guard ok_m else { return CodecError.NeedMoreInput; }
    guard method == 0 || method == 1 else { return CodecError.ReservedField; }

    let param_bits:   i32 = if method == 0 { 4 } else { 5 };
    let escape_param: u32 = if method == 0 { 15 } else { 31 };

    let p_order, ok_po = br_read_u32(r, src, 4);
    guard ok_po else { return CodecError.NeedMoreInput; }

    let num_partitions: i64 = 1 << p_order;
    guard block_size % num_partitions == 0 else { return CodecError.CorruptedBitstream; }
    let part_samples: i64 = block_size >> p_order;
    guard part_samples >= predictor_order else { return CodecError.CorruptedBitstream; }

    var sample_idx: i64 = predictor_order;

    for p in 0..num_partitions {
        let count: i64 = if p == 0 { part_samples - predictor_order } else { part_samples };
        let param, ok_p = br_read_u32(r, src, param_bits);
        guard ok_p else { return CodecError.NeedMoreInput; }

        if param == escape_param {
            let raw_bps, ok_rb = br_read_u32(r, src, 5);
            guard ok_rb else { return CodecError.NeedMoreInput; }
            if raw_bps == 0 {
                for _ in 0..count {
                    out[sample_idx] = 0;
                    sample_idx += 1;
                }
            } else {
                let raw_n: i32 = raw_bps as! i32;
                for _ in 0..count {
                    let val, ok_v = br_read_i32_signed(r, src, raw_n);
                    guard ok_v else { return CodecError.NeedMoreInput; }
                    out[sample_idx] = val;
                    sample_idx += 1;
                }
            }
        } else {
            let k_bits:  i32 = param as! i32;
            let k_shift: u64 = param;
            for _ in 0..count {
                let q, ok_q = br_read_unary_zeros(r, src);
                if !ok_q {
                    if br_bits_remaining(r, src) == 0 {
                        return CodecError.NeedMoreInput;
                    }
                    return CodecError.CorruptedBitstream;
                }

                var rem: u32 = 0;
                if k_bits > 0 {
                    let rv, ok_r = br_read_u32(r, src, k_bits);
                    guard ok_r else { return CodecError.NeedMoreInput; }
                    rem = rv;
                }

                let u: u64 = ((q as u64) << k_shift) | rem;
                guard u <= 0xFFFFFFFF else { return CodecError.CorruptedBitstream; }
                let half: i64 = (u >> 1) as! i64;
                let res:  i64 = if (u & 1) == 0 { half } else { -half - 1 };
                out[sample_idx] = res as! i32;
                sample_idx += 1;
            }
        }
    }

    return CodecError.None;
}

// Decodes one RFC 9639 subframe (`CONSTANT`, `VERBATIM`, `FIXED`, or `LPC`) into `out[0..block_size]`.
fn flac_decode_subframe(
    r:          BitReader&,
    src:        const u8[:],
    out:        i32[:],
    block_size: i64,
    sub_bps:    i32,
) -> CodecError {
    guard block_size >= 1 && block_size <= out.len else { return CodecError.UnsupportedBlockSize; }
    guard sub_bps >= 1 && sub_bps <= 32 else { return CodecError.UnsupportedBitDepth; }

    let hdr, ok_hdr = br_read_u32(r, src, 8);
    guard ok_hdr else { return CodecError.NeedMoreInput; }
    guard (hdr & 0x80) == 0 else { return CodecError.CorruptedBitstream; }

    let sub_type: u32 = (hdr >> 1) & 0x3F;
    let has_wasted = (hdr & 0x01) != 0;

    var wasted: i32 = 0;
    if has_wasted {
        let k, ok_w = br_read_unary_zeros(r, src);
        if !ok_w {
            if br_bits_remaining(r, src) == 0 {
                return CodecError.NeedMoreInput;
            }
            return CodecError.CorruptedBitstream;
        }
        guard (k as i64) + 1 < sub_bps else { return CodecError.CorruptedBitstream; }
        wasted = (k as! i32) + 1;
    }

    let eff_bps: i32 = sub_bps - wasted;

    if sub_type == 0 {
        let val, ok_c = br_read_i32_signed(r, src, eff_bps);
        guard ok_c else { return CodecError.NeedMoreInput; }
        flac_fill_constant(out, block_size, val);
    } else if sub_type == 1 {
        for i in 0..block_size {
            let val, ok_v = br_read_i32_signed(r, src, eff_bps);
            guard ok_v else { return CodecError.NeedMoreInput; }
            out[i] = val;
        }
    } else if sub_type >= 8 && sub_type <= 12 {
        let order: i64 = sub_type - 8;
        guard order <= block_size else { return CodecError.CorruptedBitstream; }
        for i in 0..order {
            let warm, ok_wm = br_read_i32_signed(r, src, eff_bps);
            guard ok_wm else { return CodecError.NeedMoreInput; }
            out[i] = warm;
        }
        let res_err = flac_decode_residual(r, src, out, block_size, order);
        guard codec_ok(res_err) else { return res_err; }
        if order > 0 {
            flac_restore_fixed(out, block_size, order);
        }
    } else if sub_type >= 32 && sub_type <= 63 {
        let order: i64 = sub_type - 31;
        guard order >= 1 && order <= FLAC_MAX_LPC_ORDER && order <= block_size else {
            return CodecError.CorruptedBitstream;
        }
        for i in 0..order {
            let warm, ok_wm = br_read_i32_signed(r, src, eff_bps);
            guard ok_wm else { return CodecError.NeedMoreInput; }
            out[i] = warm;
        }

        let qlp_prec_raw, ok_qp = br_read_u32(r, src, 4);
        guard ok_qp else { return CodecError.NeedMoreInput; }
        guard qlp_prec_raw != 15 else { return CodecError.ReservedField; }
        let qlp_prec: i32 = (qlp_prec_raw as! i32) + 1;

        let qlp_shift, ok_qs = br_read_i32_signed(r, src, 5);
        guard ok_qs else { return CodecError.NeedMoreInput; }
        guard qlp_shift >= 0 else { return CodecError.CorruptedBitstream; }

        var coefs: i32[32] = [0; 32];
        for j in 0..order {
            let c, ok_c = br_read_i32_signed(r, src, qlp_prec);
            guard ok_c else { return CodecError.NeedMoreInput; }
            coefs[j] = c;
        }

        let res_err = flac_decode_residual(r, src, out, block_size, order);
        guard codec_ok(res_err) else { return res_err; }
        flac_restore_lpc(out, block_size, coefs, order, qlp_shift);
    } else {
        return CodecError.ReservedField;
    }

    if wasted > 0 {
        flac_apply_wasted_bits(out, block_size, wasted);
    }
    return CodecError.None;
}

// ---- full frame decoders ---------------------------------------------------

// Internal shared frame body decoder: decodes all subframes into `dec.ch0`/`dec.ch1`,
// verifies zero-padding alignment and frame CRC-16, and applies stereo decorrelation.
fn flac_decode_frame_body(
    dec:       FlacDecoder&,
    frame_src: const u8[:],
    hdr:       const FlacFrameHeader&,
) -> i64, CodecError {
    var br = BitReader { byte_pos: hdr.header_len, .. };

    var bps0: i32 = hdr.bits_per_sample;
    var bps1: i32 = hdr.bits_per_sample;
    if hdr.channel_assignment == FLAC_CHAN_LEFT_SIDE
        || hdr.channel_assignment == FLAC_CHAN_MID_SIDE {
        bps1 += 1;
    } else if hdr.channel_assignment == FLAC_CHAN_RIGHT_SIDE {
        bps0 += 1;
    }

    let err0 = flac_decode_subframe(br, frame_src, dec.ch0, hdr.block_size, bps0);
    guard codec_ok(err0) else { return 0, err0; }

    if hdr.channels == 2 {
        let err1 = flac_decode_subframe(br, frame_src, dec.ch1, hdr.block_size, bps1);
        guard codec_ok(err1) else { return 0, err1; }
    }

    // RFC 9639 Section 9.3: zero-pad remaining bits to the next byte boundary.
    let pad_bits = br.bit_count & 7;
    if pad_bits > 0 {
        let pad_val, ok_pad = br_read_u32(br, frame_src, pad_bits);
        guard ok_pad else { return 0, CodecError.NeedMoreInput; }
        guard pad_val == 0 else { return 0, CodecError.CorruptedBitstream; }
    }

    let body_end = br_bytes_consumed(br);
    guard body_end >= hdr.header_len && body_end + 2 <= frame_src.len else {
        return 0, CodecError.NeedMoreInput;
    }

    let expected_crc16 = codec_read_be_u16(frame_src, body_end);
    let actual_crc16 = flac_crc16(frame_src[0..body_end]);
    guard actual_crc16 == expected_crc16 else {
        return 0, CodecError.ChecksumMismatch;
    }

    if hdr.channels == 2 && hdr.channel_assignment >= FLAC_CHAN_LEFT_SIDE {
        flac_decorrelate_stereo(dec.ch0, dec.ch1, hdr.block_size, hdr.channel_assignment);
    }

    return body_end + 2, CodecError.None;
}

// Decodes one RFC 9639 FLAC frame into bit-exact interleaved `i32` PCM samples.
//
// Example:
//   var dec = FlacDecoder { .. };
//   let off, err = flac_parse_stream_header(flac_bytes, dec);
//   let res = flac_decode_frame_i32(dec, flac_bytes[off..], pcm_i32);
fn flac_decode_frame_i32(
    dec:       FlacDecoder&,
    frame_src: const u8[:],
    out_i32:   i32[:],
) -> DecodeResult {
    let hdr, hdr_err = flac_parse_frame_header(dec, frame_src);
    guard codec_ok(hdr_err) else {
        return DecodeResult { err: hdr_err, .. };
    }

    let needed = hdr.block_size * hdr.channels;
    guard out_i32.len >= needed else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall, .. };
    }

    let consumed, body_err = flac_decode_frame_body(dec, frame_src, hdr);
    guard codec_ok(body_err) else {
        return DecodeResult { err: body_err, .. };
    }

    flac_interleave_i32(dec.ch0, dec.ch1, hdr.channels, hdr.block_size, out_i32);
    return DecodeResult {
        bytes_consumed: consumed,
        frames_written: hdr.block_size,
        err:            CodecError.None,
    };
}

// Decodes one RFC 9639 FLAC frame into normalized interleaved `f32` PCM samples in `[-1.0, 1.0)`.
//
// Example:
//   var dec = FlacDecoder { .. };
//   let off, err = flac_parse_stream_header(flac_bytes, dec);
//   let res = flac_decode_frame_f32(dec, flac_bytes[off..], pcm_f32);
fn flac_decode_frame_f32(
    dec:       FlacDecoder&,
    frame_src: const u8[:],
    out_f32:   f32[:],
) -> DecodeResult {
    let hdr, hdr_err = flac_parse_frame_header(dec, frame_src);
    guard codec_ok(hdr_err) else {
        return DecodeResult { err: hdr_err, .. };
    }

    let needed = hdr.block_size * hdr.channels;
    guard out_f32.len >= needed else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall, .. };
    }

    let consumed, body_err = flac_decode_frame_body(dec, frame_src, hdr);
    guard codec_ok(body_err) else {
        return DecodeResult { err: body_err, .. };
    }

    flac_interleave_f32(dec.ch0, dec.ch1, hdr.channels, hdr.block_size, hdr.bits_per_sample, out_f32);
    return DecodeResult {
        bytes_consumed: consumed,
        frames_written: hdr.block_size,
        err:            CodecError.None,
    };
}
