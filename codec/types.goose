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
    Flac,
    Mp3,
    AacAdts,
    OggOpus,
    OggVorbis,
    OggFlac,
    Mpc,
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
    let b0: u16 = src[off];
    let b1: u16 = src[off + 1];
    return b0 | (b1 << 8);
}

// Reads a little-endian `u32` at `off` (caller ensures `off + 4 <= src.len`).
inline fn codec_read_le_u32(src: const u8[:], off: i64) -> u32 {
    let b0: u32 = src[off];
    let b1: u32 = src[off + 1];
    let b2: u32 = src[off + 2];
    let b3: u32 = src[off + 3];
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

// Reads a big-endian `u16` at `off` (caller ensures `off + 2 <= src.len`).
inline fn codec_read_be_u16(src: const u8[:], off: i64) -> u16 {
    let b0: u16 = src[off];
    let b1: u16 = src[off + 1];
    return (b0 << 8) | b1;
}

// Reads a big-endian `u32` at `off` (caller ensures `off + 4 <= src.len`).
inline fn codec_read_be_u32(src: const u8[:], off: i64) -> u32 {
    let b0: u32 = src[off];
    let b1: u32 = src[off + 1];
    let b2: u32 = src[off + 2];
    let b3: u32 = src[off + 3];
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
}

// Auto-detects the audio format from leading stream bytes (mirrors `detect_container_format`).
//
// Example:
//   codec_detect_format("fLaC...") -> AudioFormat.Flac
fn codec_detect_format(src: const u8[:]) -> AudioFormat {
    if src.len >= 12 &&
       src[0] == 'R' && src[1] == 'I' && src[2] == 'F' && src[3] == 'F' &&
       src[8] == 'W' && src[9] == 'A' && src[10] == 'V' && src[11] == 'E' {
        return AudioFormat.Wav;
    }
    if src.len >= 4 && src[0] == 'f' && src[1] == 'L' && src[2] == 'a' && src[3] == 'C' {
        return AudioFormat.Flac;
    }
    if src.len >= 28 && src[0] == 'O' && src[1] == 'g' && src[2] == 'g' && src[3] == 'S' {
        let segs: i64 = src[26];
        let body_off = 27 + segs;
        if body_off + 8 <= src.len &&
           src[body_off] == 'O' && src[body_off + 1] == 'p' &&
           src[body_off + 2] == 'u' && src[body_off + 3] == 's' &&
           src[body_off + 4] == 'H' && src[body_off + 5] == 'e' &&
           src[body_off + 6] == 'a' && src[body_off + 7] == 'd' {
            return AudioFormat.OggOpus;
        }
        if body_off + 7 <= src.len &&
           src[body_off] == 0x01 && src[body_off + 1] == 'v' &&
           src[body_off + 2] == 'o' && src[body_off + 3] == 'r' &&
           src[body_off + 4] == 'b' && src[body_off + 5] == 'i' &&
           src[body_off + 6] == 's' {
            return AudioFormat.OggVorbis;
        }
        if body_off + 5 <= src.len &&
           src[body_off] == 0x7F && src[body_off + 1] == 'F' &&
           src[body_off + 2] == 'L' && src[body_off + 3] == 'A' &&
           src[body_off + 4] == 'C' {
            return AudioFormat.OggFlac;
        }
    }
    if src.len >= 4 && src[0] == 'M' && src[1] == 'P' && src[2] == 'C' && src[3] == 'K' {
        return AudioFormat.Mpc;
    }
    if src.len >= 4 && src[0] == 'M' && src[1] == 'P' && src[2] == '+' && (src[3] == 0x07 || src[3] == 0x17) {
        return AudioFormat.Mpc;
    }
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
            let body: i64 = ((b6 as i64) << 21) | ((b7 as i64) << 14) | ((b8 as i64) << 7) | b9;
            let ftr:  i64 = if (src[pos + 5] & 0x10) != 0 { 10 } else { 0 };
            let next_pos = pos + 10 + body + ftr;
            if next_pos <= pos || next_pos > src.len {
                break;
            }
            pos = next_pos;
        }
        if pos + 4 <= src.len {
            if src[pos] == 'M' && src[pos + 1] == 'P' && src[pos + 2] == 'C' && src[pos + 3] == 'K' {
                return AudioFormat.Mpc;
            }
            if src[pos] == 'M' && src[pos + 1] == 'P' && src[pos + 2] == '+' &&
               (src[pos + 3] == 0x07 || src[pos + 3] == 0x17) {
                return AudioFormat.Mpc;
            }
        }
        return AudioFormat.Mp3;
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
