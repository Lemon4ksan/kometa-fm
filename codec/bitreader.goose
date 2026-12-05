// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Zero-allocation MSB-first 64-bit bitstream reader with hardware `clz()` unary decoding.
// Modeled after `goose-wing/core/compress/zstd.goose` for FLAC Rice and MP3 bitstreams.
namespace kometa_codec;

import std;

const BR_MAX_UNARY_ZEROS: u32 = 65536;

// MSB-first 64-bit bit reservoir reading forward across a borrowed byte slice.
// Valid bits sit left-aligned at the top (`bit 63` down to `bit 64 - bit_count`).
struct BitReader {
    byte_pos:  i64 = 0,
    bit_buf:   u64 = 0,
    bit_count: i32 = 0,
}

// Refills `r.bit_buf` from `src` until `r.bit_count > 56` or `src` is exhausted.
// Uses a fast 8-byte unrolled load when at least 8 bytes remain and `bit_count == 0`.
checkfree fn br_refill(r: BitReader&, src: const u8[:]) {
    var pos = r.byte_pos;
    guard pos >= 0 && pos < src.len else { return; }
    if r.bit_count == 0 && pos + 7 < src.len {
        let b0: u64 = src[pos];
        let b1: u64 = src[pos + 1];
        let b2: u64 = src[pos + 2];
        let b3: u64 = src[pos + 3];
        let b4: u64 = src[pos + 4];
        let b5: u64 = src[pos + 5];
        let b6: u64 = src[pos + 6];
        let b7: u64 = src[pos + 7];
        r.bit_buf = (b0 << 56) | (b1 << 48) | (b2 << 40) | (b3 << 32) |
            (b4 << 24) | (b5 << 16) | (b6 << 8) | b7;
        r.bit_count = 64;
        r.byte_pos = pos + 8;
        return;
    }
    while r.bit_count <= 56 && pos < src.len {
        let b:     u64 = src[pos];
        let shift: u64 = (56 - r.bit_count) as! u64;
        r.bit_buf |= b << shift;
        r.bit_count += 8;
        pos += 1;
    }
    r.byte_pos = pos;
}

// Peeks the top `n` bits (`1 <= n <= 32`) without advancing. Caller must ensure `r.bit_count >= n`.
inline fn br_peek_u32(r: const BitReader&, n: i32) -> u32 {
    guard n > 0 && n <= 32 else { return 0; }
    let shift: u64 = (64 - n) as! u64;
    return (r.bit_buf >> shift) as! u32;
}

// Consumes `n` bits (`0 <= n <= r.bit_count`) from the top of `r.bit_buf`.
inline fn br_consume(r: BitReader&, n: i32) {
    guard n > 0 else { return; }
    if n >= 64 {
        r.bit_buf = 0;
        r.bit_count = 0;
        return;
    }
    r.bit_buf <<= (n as! u64);
    r.bit_count -= n;
}

// Reads `n` unsigned bits (`0 <= n <= 32`) MSB-first, failing closed on underflow.
//
// Example:
//   src = [0xAB, 0xCD] -> br_read_u32(r, src, 12) == (0xABC, true)
fn br_read_u32(r: BitReader&, src: const u8[:], n: i32) -> u32, bool {
    guard n >= 0 && n <= 32 else { return 0, false; }
    if n == 0 {
        return 0, true;
    }
    if r.bit_count < n {
        br_refill(r, src);
    }
    guard r.bit_count >= n else { return 0, false; }
    let val = br_peek_u32(r, n);
    br_consume(r, n);
    return val, true;
}

// Reads `n` signed two's-complement bits (`1 <= n <= 32`) MSB-first with sign extension.
//
// Example:
//   5-bit `11111` -> br_read_i32_signed(r, src, 5) == (-1, true)
fn br_read_i32_signed(r: BitReader&, src: const u8[:], n: i32) -> i32, bool {
    guard n >= 1 && n <= 32 else { return 0, false; }
    let raw, ok = br_read_u32(r, src, n);
    guard ok else { return 0, false; }
    if n == 32 {
        return raw as! i32, true;
    }
    let shift = 32 - n;
    let signed_val = ((raw as! i32) << shift) >> shift;
    return signed_val, true;
}

// Reads a Rice/Golomb unary code: counts leading `0` bits via hardware `clz()` and
// consumes the terminating `1` bit. Fails closed on EOF or runaway zero streams.
//
// Example:
//   bits `0001...` -> br_read_unary_zeros(r, src) == (3, true)
fn br_read_unary_zeros(r: BitReader&, src: const u8[:]) -> u32, bool {
    var zeros: u32 = 0;
    loop {
        if r.bit_count == 0 {
            br_refill(r, src);
            guard r.bit_count > 0 else { return 0, false; }
        }
        if r.bit_buf != 0 {
            let lz = clz(r.bit_buf) as! i32;
            if lz < r.bit_count {
                let total = zeros + (lz as! u32);
                guard total <= BR_MAX_UNARY_ZEROS else { return 0, false; }
                br_consume(r, lz + 1);
                return total, true;
            }
        }
        let avail = r.bit_count as! u32;
        guard zeros <= BR_MAX_UNARY_ZEROS && avail <= BR_MAX_UNARY_ZEROS - zeros else {
            return 0, false;
        }
        zeros += avail;
        r.bit_buf = 0;
        r.bit_count = 0;
    }
}

// Discards 0..7 padding bits to align `r` to the next byte boundary.
inline fn br_align_byte(r: BitReader&) {
    let rem = r.bit_count & 7;
    if rem > 0 {
        br_consume(r, rem);
    }
}

// Returns the exact number of whole bytes consumed from `src` (valid when byte-aligned).
inline fn br_bytes_consumed(r: const BitReader&) -> i64 {
    return r.byte_pos - (r.bit_count >> 3);
}

// Returns the exact number of bits still unread in `src` + `r.bit_buf`.
inline fn br_bits_remaining(r: const BitReader&, src: const u8[:]) -> i64 {
    let rem_bytes = if r.byte_pos >= 0 && r.byte_pos <= src.len { src.len - r.byte_pos } else { 0 };
    return rem_bytes * 8 + r.bit_count;
}

// Reads a single aligned byte directly (refills if needed). Caller should call `br_align_byte` first.
inline fn br_read_aligned_u8(r: BitReader&, src: const u8[:]) -> u8, bool {
    let v, ok = br_read_u32(r, src, 8);
    return v as! u8, ok;
}
