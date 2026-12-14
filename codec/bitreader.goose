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
// Uses up to two fast 4-byte BE loads across non-empty reservoir states, plus byte tail.
checkfree fn refill(r: BitReader&, src: const u8[:]) {
    var pos = r.byte_pos;
    let slen = src.len;
    guard pos >= 0 && pos < slen else { return; }
    guard r.bit_count >= 0 && r.bit_count <= 64 else { return; }
    if r.bit_count <= 32 && pos + 3 < slen {
        let w: u64 = ((src[pos] as u64) << 24) |
            ((src[pos + 1] as u64) << 16) |
            ((src[pos + 2] as u64) << 8) |
            src[pos + 3];
        let shift: u64 = (32 - r.bit_count) as! u64;
        r.bit_buf |= w << shift;
        r.bit_count += 32;
        pos += 4;
    }
    if r.bit_count <= 32 && pos + 3 < slen {
        let w: u64 = ((src[pos] as u64) << 24) |
            ((src[pos + 1] as u64) << 16) |
            ((src[pos + 2] as u64) << 8) |
            src[pos + 3];
        let shift: u64 = (32 - r.bit_count) as! u64;
        r.bit_buf |= w << shift;
        r.bit_count += 32;
        pos += 4;
    }
    while r.bit_count <= 56 && pos < slen {
        let b:     u64 = src[pos];
        let shift: u64 = (56 - r.bit_count) as! u64;
        r.bit_buf |= b << shift;
        r.bit_count += 8;
        pos += 1;
    }
    r.byte_pos = pos;
}

// Peeks the top `n` bits (`1 <= n <= 32`) without advancing. Caller must ensure `r.bit_count >= n`.
inline fn peek_u32(r: const BitReader&, n: i32) -> u32 {
    guard n > 0 && n <= 32 else { return 0; }
    let shift: u64 = (64 - n) as! u64;
    return (r.bit_buf >> shift) as! u32;
}

// Consumes `n` bits (`0 <= n <= r.bit_count`) from the top of `r.bit_buf`.
inline fn consume(r: BitReader&, n: i32) {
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
//   src = [0xAB, 0xCD] -> r.read_u32(src, 12) == (0xABC, true)
fn read_u32(r: BitReader&, src: const u8[:], n: i32) -> u32, bool {
    guard n >= 0 && n <= 32 else { return 0, false; }
    if n == 0 {
        return 0, true;
    }
    if r.bit_count < n {
        r.refill(src);
    }
    guard r.bit_count >= n else { return 0, false; }
    let val = r.peek_u32(n);
    r.consume(n);
    return val, true;
}

// Reads `n` signed two's-complement bits (`1 <= n <= 32`) MSB-first with sign extension.
//
// Example:
//   5-bit `11111` -> r.read_i32_signed(src, 5) == (-1, true)
fn read_i32_signed(r: BitReader&, src: const u8[:], n: i32) -> i32, bool {
    guard n >= 1 && n <= 32 else { return 0, false; }
    let raw, ok = r.read_u32(src, n);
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
//   bits `0001...` -> r.read_unary_zeros(src) == (3, true)
fn read_unary_zeros(r: BitReader&, src: const u8[:]) -> u32, bool {
    var zeros: u32 = 0;
    loop {
        if r.bit_count == 0 {
            r.refill(src);
            guard r.bit_count > 0 else { return 0, false; }
        }
        if r.bit_buf != 0 {
            let lz = clz(r.bit_buf) as! i32;
            if lz < r.bit_count {
                let total = zeros + (lz as! u32);
                guard total <= BR_MAX_UNARY_ZEROS else { return 0, false; }
                r.consume(lz + 1);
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
inline fn align_byte(r: BitReader&) {
    let rem = r.bit_count & 7;
    if rem > 0 {
        r.consume(rem);
    }
}

// Returns the exact number of whole bytes consumed from `src` (valid when byte-aligned).
inline fn bytes_consumed(r: const BitReader&) -> i64 {
    return r.byte_pos - (r.bit_count >> 3);
}

// Returns the exact number of bits still unread in `src` + `r.bit_buf`.
inline fn bits_remaining(r: const BitReader&, src: const u8[:]) -> i64 {
    let rem_bytes = if r.byte_pos >= 0 && r.byte_pos <= src.len { src.len - r.byte_pos } else { 0 };
    return rem_bytes * 8 + r.bit_count;
}

// Reads a single aligned byte directly (refills if needed). Caller should call `align_byte` first.
fn read_aligned_u8(r: BitReader&, src: const u8[:]) -> u8, bool {
    let v, ok = r.read_u32(src, 8);
    return v as! u8, ok;
}
