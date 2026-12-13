// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation MP3 (MPEG-1/2/2.5 Layer III) and AAC ADTS frame
// header parsers and 2-frame lookahead sync scanner.
namespace kometa;

import std;

enum AudioCodec { Unknown, Mp3, AacAdts }

enum FrameSyncMode { Streaming, EndOfStream }

enum FrameSyncStatus { Found, NeedMore, Invalid }

struct AudioFrameInfo {
    codec:        AudioCodec = AudioCodec.Unknown,
    offset:       i64        = 0,
    length:       i64        = 0,
    sample_rate:  u32        = 0,
    bitrate_kbps: u32        = 0,
    samples:      u32        = 0,
    duration_us:  u64        = 0,
    channels:     u8         = 0,
    profile_key:  u32        = 0,
}

const SYNC_BYTE_FF: u8 = 0xFF;

// MP3 header bitfields and limits (ISO/IEC 11172-3, 13818-3, MPEG-2.5).
const MP3_HEADER_BYTES:     i64 = 4;
const MP3_SYNC_B1_MASK:     u8  = 0xE6;
const MP3_SYNC_B1_VAL:      u8  = 0xE2;
const MP3_VERSION_RESERVED: u8  = 1;
const MP3_VERSION_1:        u8  = 3;
const MP3_LAYER_III:        u8  = 1;
const MP3_BITRATE_FREE:     u8  = 0;
const MP3_BITRATE_BAD:      u8  = 15;
const MP3_SR_RESERVED:      u8  = 3;
const MP3_MODE_MONO:        u8  = 3;
const MP3_V1_L3_SAMPLES:    u32 = 1152;
const MP3_V2_L3_SAMPLES:    u32 = 576;
const MP3_V1_FRAME_COEFF:   u32 = 144;
const MP3_V2_FRAME_COEFF:   u32 = 72;

// AAC ADTS header bitfields and limits (ISO/IEC 13818-7 / 14496-3).
const ADTS_MIN_HEADER_BYTES:     i64 = 7;
const ADTS_MIN_HEADER_BYTES_U32: u32 = 7;
const ADTS_CRC_HEADER_BYTES_U32: u32 = 9;
const ADTS_SYNC_B1_MASK:         u8  = 0xF6;
const ADTS_SYNC_B1_VAL:          u8  = 0xF0;
const ADTS_SAMPLE_RATE_COUNT:    u8  = 13;
const ADTS_MAX_FRAME_BYTES:      u32 = 8191;
const ADTS_SAMPLES_PER_BLOCK:    u32 = 1024;

// Profile key codec tags (stored in bits 31..28 of profile_key).
const PROFILE_CODEC_MP3:  u32 = 1;
const PROFILE_CODEC_ADTS: u32 = 2;

const USEC_PER_SEC: u64 = 1_000_000;

// ID3v2 prefix constants (ID3v2.2 / v2.3 / v2.4).
const FRAME_ID3V2_HEADER_BYTES:       i64 = 10;
const FRAME_ID3V2_FOOTER_BYTES:       i64 = 10;
const FRAME_ID3V2_VERSION_4:          u8  = 4;
const FRAME_ID3V2_VERSION_INVALID:    u8  = 0xFF;
const FRAME_ID3V2_FLAG_FOOTER:        u8  = 0x10;
const FRAME_ID3V2_SYNCHSAFE_HIGH_BIT: u8  = 0x80;

// MPEG-1 Layer III bitrate table (kbps), indexed by 4-bit header field.
const MP3_V1_L3_BITRATES: u32[16] = [
    0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0,
];

// MPEG-2 / MPEG-2.5 Layer III bitrate table (kbps), indexed by 4-bit header field.
const MP3_V2_L3_BITRATES: u32[16] = [
    0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0,
];

// MP3 sample rate table (Hz), indexed by (mpeg_version * 4 + sr_idx):
// version 0 = MPEG-2.5, 1 = reserved, 2 = MPEG-2, 3 = MPEG-1.
const MP3_SAMPLE_RATES: u32[16] = [
    11025, 12000, 8000, 0,
    0, 0, 0, 0,
    22050, 24000, 16000, 0,
    44100, 48000, 32000, 0,
];

// ADTS sampling frequency table (Hz), entries 0..12 valid, 13..15 reserved.
const ADTS_SAMPLE_RATES: u32[16] = [
    96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
    16000, 12000, 11025, 8000, 7350, 0, 0, 0,
];

// ADTS channel configuration to channel count lookup (0 = AOT-defined, 7 = 7.1 -> 8 ch).
const ADTS_CHANNEL_COUNTS: u8[8] = [0, 1, 2, 3, 4, 5, 6, 8];

// Decodes a 4-byte MP3 Layer III header without any bounds checks.
checkfree fn mp3_decode_header_bytes(hdr: u8[4], offset: i64) -> AudioFrameInfo, bool {
    let b0 = hdr[0];
    let b1 = hdr[1];
    let b2 = hdr[2];
    let b3 = hdr[3];

    guard b0 == SYNC_BYTE_FF && (b1 & 0xE0) == 0xE0 else {
        return AudioFrameInfo {}, false;
    }

    let version: u8 = (b1 >> 3) & 0x03;
    let layer:   u8 = (b1 >> 1) & 0x03;
    guard version != MP3_VERSION_RESERVED && layer == MP3_LAYER_III else {
        return AudioFrameInfo {}, false;
    }

    let br_idx_u8: u8 = (b2 >> 4) & 0x0F;
    let sr_idx_u8: u8 = (b2 >> 2) & 0x03;
    guard br_idx_u8 != MP3_BITRATE_FREE && br_idx_u8 != MP3_BITRATE_BAD && sr_idx_u8 != MP3_SR_RESERVED else {
        return AudioFrameInfo {}, false;
    }

    let br_idx:  i64 = br_idx_u8;
    let sr_idx:  i64 = sr_idx_u8;
    let ver_i64: i64 = version;
    let is_v1 = version == MP3_VERSION_1;

    let bitrate_kbps: u32 = if is_v1 {
        MP3_V1_L3_BITRATES[br_idx % 16]
    } else {
        MP3_V2_L3_BITRATES[br_idx % 16]
    };
    let sample_rate: u32 = MP3_SAMPLE_RATES[(ver_i64 * 4 + sr_idx) % 16];
    guard bitrate_kbps > 0 && sample_rate > 0 else {
        return AudioFrameInfo {}, false;
    }

    let padding:   u32 = (b2 >> 1) & 0x01;
    let coeff:     u32 = if is_v1 { MP3_V1_FRAME_COEFF } else { MP3_V2_FRAME_COEFF };
    let samples:   u32 = if is_v1 { MP3_V1_L3_SAMPLES } else { MP3_V2_L3_SAMPLES };
    let frame_len: u32 = (coeff * bitrate_kbps * 1000) / sample_rate + padding;

    let samples_u64: u64 = samples;
    let sr_u64:      u64 = sample_rate;
    let duration_us: u64 = (samples_u64 * USEC_PER_SEC) / sr_u64;
    let channels:    u8  = if ((b3 >> 6) & 0x03) == MP3_MODE_MONO { 1 } else { 2 };
    let ver_u32:     u32 = version;
    let profile_key: u32 = (PROFILE_CODEC_MP3 << 28) | (ver_u32 << 24) | sample_rate;

    return AudioFrameInfo {
        codec:        AudioCodec.Mp3,
        offset:       offset,
        length:       frame_len,
        sample_rate:  sample_rate,
        bitrate_kbps: bitrate_kbps,
        samples:      samples,
        duration_us:  duration_us,
        channels:     channels,
        profile_key:  profile_key,
    }, true;
}

// Parses an MPEG-1/2/2.5 Layer III frame header starting at `pos` in `buf`.
//
// Example:
//   let hdr: u8[4] = [0xFF, 0xFB, 0x90, 0x00];
//   let info, ok = kometa::frame_parse_mp3_header(hdr, 0);
//   // ok == true, info.length == 417, info.sample_rate == 44100, info.bitrate_kbps == 128
fn frame_parse_mp3_header(buf: const u8[:], pos: i64) -> AudioFrameInfo, bool {
    guard pos >= 0 && pos <= buf.len && buf.len - pos >= MP3_HEADER_BYTES else {
        return AudioFrameInfo {}, false;
    }
    let hdr: u8[4] = [buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]];
    return mp3_decode_header_bytes(hdr, pos);
}

// Decodes a 7-byte AAC ADTS header without any bounds checks.
checkfree fn adts_decode_header_bytes(hdr: u8[7], offset: i64) -> AudioFrameInfo, bool {
    let b0 = hdr[0];
    let b1 = hdr[1];
    let b2 = hdr[2];
    let b3 = hdr[3];
    let b4 = hdr[4];
    let b5 = hdr[5];
    let b6 = hdr[6];

    guard b0 == SYNC_BYTE_FF && (b1 & ADTS_SYNC_B1_MASK) == ADTS_SYNC_B1_VAL else {
        return AudioFrameInfo {}, false;
    }

    let sr_idx_u8: u8 = (b2 >> 2) & 0x0F;
    guard sr_idx_u8 < ADTS_SAMPLE_RATE_COUNT else {
        return AudioFrameInfo {}, false;
    }

    let sr_idx_i64:  i64 = sr_idx_u8;
    let sample_rate: u32 = ADTS_SAMPLE_RATES[sr_idx_i64 % 16];
    guard sample_rate > 0 else {
        return AudioFrameInfo {}, false;
    }

    let protection_absent: u8 = b1 & 0x01;
    let header_size: u32 = if protection_absent != 0 {
        ADTS_MIN_HEADER_BYTES_U32
    } else {
        ADTS_CRC_HEADER_BYTES_U32
    };

    let len_hi:    u32 = b3 & 0x03;
    let len_mid:   u32 = b4;
    let len_lo:    u32 = (b5 >> 5) & 0x07;
    let frame_len: u32 = (len_hi << 11) | (len_mid << 3) | len_lo;
    guard frame_len >= header_size && frame_len <= ADTS_MAX_FRAME_BYTES else {
        return AudioFrameInfo {}, false;
    }

    let ch_cfg_u8:  u8  = ((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03);
    let ch_cfg_i64: i64 = ch_cfg_u8;
    let channels:   u8  = ADTS_CHANNEL_COUNTS[ch_cfg_i64 % 8];

    let num_rdb:       u32 = b6 & 0x03;
    let samples:       u32 = ADTS_SAMPLES_PER_BLOCK * (num_rdb + 1);
    let samples_u64:   u64 = samples;
    let sr_u64:        u64 = sample_rate;
    let duration_us:   u64 = (samples_u64 * USEC_PER_SEC) / sr_u64;
    let frame_len_u64: u64 = frame_len;
    let bitrate_kbps:  u32 = ((frame_len_u64 * 8 * sr_u64) / (samples_u64 * 1000)) as! u32;

    let object_type: u32 = (b2 >> 6) & 0x03;
    let sr_idx_u32:  u32 = sr_idx_u8;
    let ch_cfg_u32:  u32 = ch_cfg_u8;
    let profile_key: u32 = (PROFILE_CODEC_ADTS << 28) | (object_type << 8) | (sr_idx_u32 << 4) | ch_cfg_u32;

    return AudioFrameInfo {
        codec:        AudioCodec.AacAdts,
        offset:       offset,
        length:       frame_len,
        sample_rate:  sample_rate,
        bitrate_kbps: bitrate_kbps,
        samples:      samples,
        duration_us:  duration_us,
        channels:     channels,
        profile_key:  profile_key,
    }, true;
}

// Parses an AAC ADTS frame header starting at `pos` in `buf`.
//
// Example:
//   let hdr: u8[7] = [0xFF, 0xF1, 0x50, 0x80, 0x20, 0x1F, 0xFC];
//   let info, ok = kometa::frame_parse_adts_header(hdr, 0);
//   // ok == true, info.length == 256, info.sample_rate == 44100, info.channels == 2
fn frame_parse_adts_header(buf: const u8[:], pos: i64) -> AudioFrameInfo, bool {
    guard pos >= 0 && pos <= buf.len && buf.len - pos >= ADTS_MIN_HEADER_BYTES else {
        return AudioFrameInfo {}, false;
    }
    let hdr: u8[7] = [
        buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3],
        buf[pos + 4], buf[pos + 5], buf[pos + 6],
    ];
    return adts_decode_header_bytes(hdr, pos);
}

// Decodes a 10-byte ID3v2 header and returns the total tag byte length, or 0 if invalid.
checkfree fn frame_id3v2_decode_header_bytes(hdr: u8[10]) -> i64 {
    guard hdr[0] == 'I' && hdr[1] == 'D' && hdr[2] == '3' else {
        return 0;
    }
    guard hdr[3] != FRAME_ID3V2_VERSION_INVALID && hdr[4] != FRAME_ID3V2_VERSION_INVALID else {
        return 0;
    }
    let bad_sync = (hdr[6] | hdr[7] | hdr[8] | hdr[9]) & FRAME_ID3V2_SYNCHSAFE_HIGH_BIT;
    guard bad_sync == 0 else {
        return 0;
    }

    let s0:        i64 = hdr[6];
    let s1:        i64 = hdr[7];
    let s2:        i64 = hdr[8];
    let s3:        i64 = hdr[9];
    let body_size: i64 = (s0 << 21) | (s1 << 14) | (s2 << 7) | s3;
    let footer: i64 = if hdr[3] == FRAME_ID3V2_VERSION_4 && (hdr[5] & FRAME_ID3V2_FLAG_FOOTER) != 0 {
        FRAME_ID3V2_FOOTER_BYTES
    } else {
        0
    };
    return FRAME_ID3V2_HEADER_BYTES + body_size + footer;
}

// Returns the total byte length of a leading ID3v2 tag if `buf` starts with a
// valid `"ID3"` header and synchsafe size, or 0 otherwise.
//
// Example:
//   let tag: u8[10] = ['I', 'D', '3', 3, 0, 0, 0, 0, 0x02, 0x01];
//   let skip = kometa::frame_skip_id3v2_prefix(tag); // 267
fn frame_skip_id3v2_prefix(buf: const u8[:]) -> i64 {
    guard buf.len >= FRAME_ID3V2_HEADER_BYTES else {
        return 0;
    }
    let hdr: u8[10] = [
        buf[0], buf[1], buf[2], buf[3], buf[4],
        buf[5], buf[6], buf[7], buf[8], buf[9],
    ];
    return frame_id3v2_decode_header_bytes(hdr);
}

// Attempts to parse a candidate MP3 or ADTS header at `pos`.
// Returns Found on a valid header, NeedMore if a matching sync prefix is cut
// off at the end of a streaming buffer, or Invalid otherwise.
fn frame_try_parse_candidate(buf: const u8[:], pos: i64, mode: FrameSyncMode) -> AudioFrameInfo, FrameSyncStatus {
    guard buf[pos] == SYNC_BYTE_FF else {
        return AudioFrameInfo {}, FrameSyncStatus.Invalid;
    }
    let rem = buf.len - pos;
    if rem < 2 {
        if mode == FrameSyncMode.Streaming {
            return AudioFrameInfo {}, FrameSyncStatus.NeedMore;
        }
        return AudioFrameInfo {}, FrameSyncStatus.Invalid;
    }

    let b1 = buf[pos + 1];
    if (b1 & ADTS_SYNC_B1_MASK) == ADTS_SYNC_B1_VAL {
        if rem < ADTS_MIN_HEADER_BYTES {
            if mode == FrameSyncMode.Streaming {
                return AudioFrameInfo {}, FrameSyncStatus.NeedMore;
            }
            return AudioFrameInfo {}, FrameSyncStatus.Invalid;
        }
        let info, ok = frame_parse_adts_header(buf, pos);
        if ok {
            return info, FrameSyncStatus.Found;
        }
        return AudioFrameInfo {}, FrameSyncStatus.Invalid;
    }

    if (b1 & MP3_SYNC_B1_MASK) == MP3_SYNC_B1_VAL {
        if rem < MP3_HEADER_BYTES {
            if mode == FrameSyncMode.Streaming {
                return AudioFrameInfo {}, FrameSyncStatus.NeedMore;
            }
            return AudioFrameInfo {}, FrameSyncStatus.Invalid;
        }
        let info, ok = frame_parse_mp3_header(buf, pos);
        if ok {
            return info, FrameSyncStatus.Found;
        }
        return AudioFrameInfo {}, FrameSyncStatus.Invalid;
    }

    return AudioFrameInfo {}, FrameSyncStatus.Invalid;
}

// Confirms a candidate frame using 2-frame lookahead of matching codec and profile_key.
fn frame_confirm_lookahead(buf: const u8[:], info: AudioFrameInfo, mode: FrameSyncMode) -> FrameSyncStatus {
    let rem = buf.len - info.offset;
    if info.length > rem {
        return FrameSyncStatus.NeedMore;
    }
    if info.length == rem {
        if mode == FrameSyncMode.EndOfStream {
            return FrameSyncStatus.Found;
        }
        return FrameSyncStatus.NeedMore;
    }

    let next_pos = info.offset + info.length;
    let next_rem = buf.len - next_pos;
    let min_hdr = if info.codec == AudioCodec.AacAdts {
        ADTS_MIN_HEADER_BYTES
    } else {
        MP3_HEADER_BYTES
    };
    if next_rem < min_hdr {
        return FrameSyncStatus.NeedMore;
    }

    if info.codec == AudioCodec.AacAdts {
        let next_info, ok = frame_parse_adts_header(buf, next_pos);
        if ok && next_info.profile_key == info.profile_key {
            return FrameSyncStatus.Found;
        }
        return FrameSyncStatus.Invalid;
    }

    if info.codec == AudioCodec.Mp3 {
        let next_info, ok = frame_parse_mp3_header(buf, next_pos);
        if ok && next_info.profile_key == info.profile_key {
            return FrameSyncStatus.Found;
        }
        return FrameSyncStatus.Invalid;
    }

    return FrameSyncStatus.Invalid;
}

// Scans forward from `start_pos` for the next MP3 or AAC ADTS frame confirmed
// by a matching second header at `offset + length` (or exact EOF in EndOfStream mode).
//
// Example:
//   let info, status = kometa::frame_sync_next(buf, 0, kometa::FrameSyncMode.Streaming);
//   if status == kometa::FrameSyncStatus.Found {
//       // consume buf[info.offset..info.offset + info.length]
//   }
fn frame_sync_next(buf: const u8[:], start_pos: i64, mode: FrameSyncMode) -> AudioFrameInfo, FrameSyncStatus {
    guard start_pos >= 0 else {
        return AudioFrameInfo {}, FrameSyncStatus.Invalid;
    }
    guard start_pos < buf.len else {
        return AudioFrameInfo {}, FrameSyncStatus.NeedMore;
    }

    let n = buf.len;
    var pos = start_pos;
    while pos < n {
        let cand, cand_status = frame_try_parse_candidate(buf, pos, mode);
        if cand_status == FrameSyncStatus.NeedMore {
            return AudioFrameInfo {}, FrameSyncStatus.NeedMore;
        }
        if cand_status == FrameSyncStatus.Found {
            let conf = frame_confirm_lookahead(buf, cand, mode);
            if conf == FrameSyncStatus.Found {
                return cand, FrameSyncStatus.Found;
            }
            if conf == FrameSyncStatus.NeedMore {
                return AudioFrameInfo {}, FrameSyncStatus.NeedMore;
            }
        }
        pos += 1;
    }

    return AudioFrameInfo {}, FrameSyncStatus.Invalid;
}
