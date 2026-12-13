// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Core audio codec contracts, error codes, backend profiles, and format detection.
// Pure-Goose Sans-IO: zero heap allocations, zero C shims, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;

// Selectable codec execution profile (mirrors `TlsBackendKind` in `goose-wing`).
enum CodecBackend {
    PureGoose,
    SystemOs,
}

// Detected or configured audio container / bitstream format.
enum AudioFormat {
    Unknown,
    Wav,
    Pcm,
    Aiff,
    Flac,
    Alac,
    Mp3,
    AacAdts,
    OggOpus,
    OggVorbis,
    OggFlac,
    Dsd,
    Ac3,
    Eac3,
    WavPack,
    Ape,
    Mpc,
    Wma,
}

// Raw packet ADPCM bitstream layout passed to `init_raw_adpcm`.
enum AdpcmEncoding {
    None,
    MsAdpcm,
    ImaWav,
    ImaQt,
}

// Explicit fail-closed error status across all decoders (mirrors `CompressError` in `goose-wing`).
enum CodecError {
    None,
    NeedMoreInput,
    OutputBufferTooSmall,
    InvalidMagic,
    InvalidHeader,
    UnsupportedFormat,
    UnsupportedChannelLayout,
    UnsupportedSampleRate,
    UnsupportedBitDepth,
    UnsupportedBlockSize,
    CorruptedBitstream,
    ChecksumMismatch,
    InvalidHuffmanCode,
    ReservedField,
    BackendUnavailable,
}

// Returns true when `err` is `CodecError.None`.
inline fn ok(err: CodecError) -> bool {
    return err == CodecError.None;
}

// Parsed audio stream parameters reported by container or frame headers.
struct AudioStreamInfo {
    format:          AudioFormat = AudioFormat.Unknown,
    sample_rate:     u32         = 0,
    channels:        u8          = 0,
    bits_per_sample: u8          = 0,
    total_frames:    u64         = 0,
}

// Outcome of one incremental frame/chunk decode call.
struct DecodeResult {
    bytes_consumed: i64        = 0,
    frames_written: i64        = 0,
    err:            CodecError = CodecError.None,
}

// Reads a little-endian `u16` at `off` (caller ensures `off + 2 <= src.len`).
inline fn codec_read_le_u16(src: const u8[:], off: i64) -> u16 {
    guard off >= 0 && off <= src.len - 2 else { return 0; }
    let b0: u16 = src[off];
    let b1: u16 = src[off + 1];
    return b0 | (b1 << 8);
}

// Reads a little-endian `u32` at `off` (caller ensures `off + 4 <= src.len`).
inline fn codec_read_le_u32(src: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= src.len - 4 else { return 0; }
    let b0: u32 = src[off];
    let b1: u32 = src[off + 1];
    let b2: u32 = src[off + 2];
    let b3: u32 = src[off + 3];
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

// Reads a big-endian `u16` at `off` (caller ensures `off + 2 <= src.len`).
inline fn codec_read_be_u16(src: const u8[:], off: i64) -> u16 {
    guard off >= 0 && off <= src.len - 2 else { return 0; }
    let b0: u16 = src[off];
    let b1: u16 = src[off + 1];
    return (b0 << 8) | b1;
}

// Reads a big-endian `u32` at `off` (caller ensures `off + 4 <= src.len`).
inline fn codec_read_be_u32(src: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= src.len - 4 else { return 0; }
    let b0: u32 = src[off];
    let b1: u32 = src[off + 1];
    let b2: u32 = src[off + 2];
    let b3: u32 = src[off + 3];
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
}

// ASF Header Object 16-byte GUID (30 26 B2 75 8E 66 CF 11 A6 D9 00 AA 00 62 CE 6C).
const CODEC_ASF_HEADER_GUID: u8[16] = [
    0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11,
    0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C,
];

inline fn codec_has_asf_guid(src: const u8[:]) -> bool {
    guard src.len >= 16 else { return false; }
    for i in 16 {
        if src[i] != CODEC_ASF_HEADER_GUID[i] {
            return false;
        }
    }
    return true;
}

fn codec_detect_raw_magic(src: const u8[:]) -> AudioFormat {
    if src.len >= 12 && (
        (src[0] == 'R' && src[1] == 'I' && src[2] == 'F' && src[3] == 'F')
        || (src[0] == 'R' && src[1] == 'F' && src[2] == '6' && src[3] == '4')
    ) && src[8] == 'W' && src[9] == 'A' && src[10] == 'V' && src[11] == 'E' {
        return AudioFormat.Wav;
    }
    if src.len >= 12 && src[0] == 'F' && src[1] == 'O' && src[2] == 'R' && src[3] == 'M'
        && src[8] == 'A' && src[9] == 'I' && src[10] == 'F' && (src[11] == 'F' || src[11] == 'C') {
        return AudioFormat.Aiff;
    }
    if src.len >= 4 && src[0] == 'f' && src[1] == 'L' && src[2] == 'a' && src[3] == 'C' {
        return AudioFormat.Flac;
    }
    if src.len >= 28 && src[0] == 'O' && src[1] == 'g' && src[2] == 'g' && src[3] == 'S' {
        let segs:     i64 = src[26];
        let body_off: i64 = 27 + segs;
        if body_off + 8 <= src.len && src[body_off] == 'O' && src[body_off + 1] == 'p'
            && src[body_off + 2] == 'u' && src[body_off + 3] == 's' && src[body_off + 4] == 'H'
            && src[body_off + 5] == 'e' && src[body_off + 6] == 'a' && src[body_off + 7] == 'd' {
            return AudioFormat.OggOpus;
        }
        if body_off + 7 <= src.len && src[body_off] == 0x01 && src[body_off + 1] == 'v'
            && src[body_off + 2] == 'o' && src[body_off + 3] == 'r' && src[body_off + 4] == 'b'
            && src[body_off + 5] == 'i' && src[body_off + 6] == 's' {
            return AudioFormat.OggVorbis;
        }
        if body_off + 5 <= src.len && src[body_off] == 0x7F && src[body_off + 1] == 'F'
            && src[body_off + 2] == 'L' && src[body_off + 3] == 'A' && src[body_off + 4] == 'C' {
            return AudioFormat.OggFlac;
        }
    }
    if src.len >= 4 && src[0] == 'D' && src[1] == 'S' && src[2] == 'D' && src[3] == ' ' {
        return AudioFormat.Dsd;
    }
    if src.len >= 16 && src[0] == 'F' && src[1] == 'R' && src[2] == 'M' && src[3] == '8'
        && src[12] == 'D' && src[13] == 'S' && src[14] == 'D' && src[15] == ' ' {
        return AudioFormat.Dsd;
    }
    if src.len >= 4 && src[0] == 'w' && src[1] == 'v' && src[2] == 'p' && src[3] == 'k' {
        return AudioFormat.WavPack;
    }
    if src.len >= 4 && src[0] == 'M' && src[1] == 'A' && src[2] == 'C' && src[3] == ' ' {
        return AudioFormat.Ape;
    }
    if src.len >= 4 && src[0] == 'M' && src[1] == 'P' && src[2] == 'C' && src[3] == 'K' {
        return AudioFormat.Mpc;
    }
    if src.len >= 4 && src[0] == 'M' && src[1] == 'P' && src[2] == '+' && (src[3] == 0x07 || src[3] == 0x17) {
        return AudioFormat.Mpc;
    }
    if codec_has_asf_guid(src) {
        return AudioFormat.Wma;
    }
    if src.len >= 6 && src[0] == 0x0B && src[1] == 0x77 {
        let bsid: u8 = src[5] >> 3;
        if bsid <= 10 {
            return AudioFormat.Ac3;
        }
        if bsid <= 16 {
            return AudioFormat.Eac3;
        }
    }
    if src.len >= 2 && src[0] == 0xFF {
        let b1 = src[1];
        if (b1 & 0xF6) == 0xF0 {
            return AudioFormat.AacAdts;
        }
        if (b1 & 0xE0) == 0xE0 && (b1 & 0x06) == 0x02 && (b1 & 0x18) != 0x08 {
            return AudioFormat.Mp3;
        }
    }
    return AudioFormat.Unknown;
}

// Auto-detects the audio format from leading stream bytes (mirrors `detect_container_format`).
//
// Example:
//   codec_detect_format("fLaC...") -> AudioFormat.Flac
fn codec_detect_format(src: const u8[:]) -> AudioFormat {
    if src.len >= 3 && src[0] == 'I' && src[1] == 'D' && src[2] == '3' {
        var pos: i64 = 0;
        while pos + 10 <= src.len && src[pos] == 'I' && src[pos + 1] == 'D' && src[pos + 2] == '3' {
            let b6 = src[pos + 6];
            let b7 = src[pos + 7];
            let b8 = src[pos + 8];
            let b9 = src[pos + 9];
            if ((b6 | b7 | b8 | b9) & 0x80) != 0 {
                break;
            }
            let body:     i64 = ((b6 as i64) << 21) | ((b7 as i64) << 14) | ((b8 as i64) << 7) | b9;
            let ftr:      i64 = if (src[pos + 5] & 0x10) != 0 { 10 } else { 0 };
            let next_pos: i64 = pos + 10 + body + ftr;
            if next_pos <= pos || next_pos > src.len {
                break;
            }
            pos = next_pos;
        }
        if pos > 0 && pos < src.len {
            let inner = codec_detect_raw_magic(src[pos..]);
            if inner != AudioFormat.Unknown {
                return inner;
            }
        }
        return AudioFormat.Mp3;
    }
    return codec_detect_raw_magic(src);
}
