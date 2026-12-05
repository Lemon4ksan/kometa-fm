// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose RFC 6716 Section 4.1 Opus arithmetic range decoder.
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, bit-exact with RFC 6716.
namespace kometa_codec;

import std;

const EC_SYM_BITS:    i32 = 8;
const EC_SYM_MAX:     u32 = 255;
const EC_CODE_BITS:   i32 = 32;
const EC_CODE_TOP:    u32 = 0x80000000;
const EC_CODE_BOT:    u32 = 0x00800000;
const EC_CODE_EXTRA:  i32 = 7;
const EC_WINDOW_SIZE: i32 = 32;
const EC_UINT_BITS:   i32 = 8;
const EC_BITRES:      u32 = 3;

// Linear correction thresholds for 1/8-bit fractional bit-usage accounting (`ec_tell_frac`).
const EC_TELL_FRAC_CORR: u32[8] = [
    35733, 38967, 42495, 46340, 50535, 55109, 60097, 65535,
];

// RFC 6716 Section 4.1 arithmetic range decoder state.
// Reads range-coded symbols forward from byte 0 and raw bits backward from `buf_len - 1`.
struct OpusRangeDec {
    buf_len:      i64  = 0,
    byte_pos:     i64  = 0,
    end_byte_pos: i64  = 0,
    end_window:   u32  = 0,
    nend_bits:    i32  = 0,
    nbits_total:  i32  = 0,
    rng:          u32  = 0,
    val:          u32  = 0,
    ext:          u32  = 0,
    rem:          i32  = 0,
    error:        bool = false,
}

// Computes RFC 6716 `ec_ilog(v)` = floor(log2(v)) + 1 for `v > 0`, and `0` for `v == 0`.
//
// Example:
//   ec_ilog(0) == 0, ec_ilog(1) == 1, ec_ilog(2) == 2, ec_ilog(0x80000000) == 32
inline fn ec_ilog(v: u32) -> i32 {
    if v == 0 {
        return 0;
    }
    let v64: u64 = v;
    return 64 - (clz(v64) as! i32);
}

// Reads the next byte from the forward range-coded stream, returning `0` past end of packet.
inline fn ec_read_byte(dec: OpusRangeDec&, buf: const u8[:]) -> i32 {
    if dec.byte_pos < dec.buf_len {
        let pos = dec.byte_pos;
        dec.byte_pos += 1;
        if pos >= 0 && pos < buf.len {
            return buf[pos];
        }
    }
    return 0;
}

// Reads the next byte from the backward raw-bits stream, returning `0` past start of packet.
inline fn ec_read_byte_from_end(dec: OpusRangeDec&, buf: const u8[:]) -> u32 {
    if dec.end_byte_pos < dec.buf_len {
        dec.end_byte_pos += 1;
        let idx = dec.buf_len - dec.end_byte_pos;
        if idx >= 0 && idx < buf.len {
            return buf[idx];
        }
    }
    return 0;
}

// Renormalizes `rng` and `val` whenever `rng <= EC_CODE_BOT` by shifting in bytes.
fn ec_dec_normalize(dec: OpusRangeDec&, buf: const u8[:]) {
    while dec.rng <= EC_CODE_BOT {
        dec.nbits_total += EC_SYM_BITS;
        dec.rng <<= 8;
        var sym: i32 = dec.rem;
        dec.rem = dec.ec_read_byte(buf);
        sym = ((sym << 8) | dec.rem) >> 1;
        let inv_sym: u32 = ((sym as! u32) & EC_SYM_MAX) ^ EC_SYM_MAX;
        dec.val = ((dec.val << 8) + inv_sym) & (EC_CODE_TOP - 1);
    }
}

// Initializes the RFC 6716 arithmetic range decoder on packet slice `buf`.
fn ec_init(dec: OpusRangeDec&, buf: const u8[:]) {
    dec.buf_len = buf.len;
    dec.byte_pos = 0;
    dec.end_byte_pos = 0;
    dec.end_window = 0;
    dec.nend_bits = 0;
    // EC_CODE_BITS + 1 - ((EC_CODE_BITS - EC_CODE_EXTRA) / EC_SYM_BITS) * EC_SYM_BITS == 9
    dec.nbits_total = 9;
    dec.rng = 128;
    dec.rem = dec.ec_read_byte(buf);
    dec.val = dec.rng - 1 - ((dec.rem >> 1) as! u32);
    dec.ext = 0;
    dec.error = false;
    dec.ec_dec_normalize(buf);
}

// Computes the cumulative frequency in `[0, ft)` for a symbol with total frequency `ft`.
fn ec_decode(dec: OpusRangeDec&, ft: u32) -> u32 {
    guard ft > 0 else { return 0; }
    dec.ext = dec.rng / ft;
    guard dec.ext > 0 else { return 0; }
    let s: u32 = dec.val / dec.ext;
    let m: u32 = if s + 1 < ft { s + 1 } else { ft };
    return ft - m;
}

// Computes the cumulative frequency in `[0, 1 << bits)` using a power-of-two scale.
fn ec_decode_bin(dec: OpusRangeDec&, bits: u32) -> u32 {
    guard bits < 32 else { return 0; }
    dec.ext = dec.rng >> bits;
    guard dec.ext > 0 else { return 0; }
    let s:     u32 = dec.val / dec.ext;
    let one:   u32 = 1;
    let total: u32 = one << bits;
    let m:     u32 = if s + 1 < total { s + 1 } else { total };
    return total - m;
}

// Updates the range coder interval `[fl, fh)` out of `ft` and renormalizes.
fn ec_update(dec: OpusRangeDec&, buf: const u8[:], fl: u32, fh: u32, ft: u32) {
    let s: u32 = dec.ext * (ft - fh);
    dec.val -= s;
    dec.rng = if fl > 0 { dec.ext * (fh - fl) } else { dec.rng - s };
    dec.ec_dec_normalize(buf);
}

// Decodes a single binary flag where `P(1) = 2^(-logp)`.
fn ec_dec_bit_logp(dec: OpusRangeDec&, buf: const u8[:], logp: u32) -> i32 {
    guard logp < 32 else { return 0; }
    let r:   u32  = dec.rng;
    let d:   u32  = dec.val;
    let s:   u32  = r >> logp;
    let ret: bool = d < s;
    if !ret {
        dec.val = d - s;
    }
    dec.rng = if ret { s } else { r - s };
    dec.ec_dec_normalize(buf);
    return if ret { 1 } else { 0 };
}

// Decodes a symbol from an inverse CDF table `icdf` scaled by `1 << ftb`.
fn ec_dec_icdf(dec: OpusRangeDec&, buf: const u8[:], icdf: const u8[:], ftb: u32) -> i32 {
    guard icdf.len > 0 && ftb < 32 else { return 0; }
    var s: u32 = dec.rng;
    let d: u32 = dec.val;
    let r: u32 = s >> ftb;
    var t:   u32 = s;
    var ret: i64 = -1;
    loop {
        t = s;
        ret += 1;
        if ret >= icdf.len {
            s = 0;
            break;
        }
        s = r * icdf[ret];
        if d >= s {
            break;
        }
    }
    dec.val = d - s;
    dec.rng = t - s;
    dec.ec_dec_normalize(buf);
    return ret as! i32;
}

// Internal helper decoding `1 <= bits <= 25` raw bits from the end of the packet.
fn ec_dec_bits_small(dec: OpusRangeDec&, buf: const u8[:], bits: u32) -> u32 {
    var window:    u32 = dec.end_window;
    var available: i32 = dec.nend_bits;
    if (available as! u32) < bits {
        loop {
            let b = dec.ec_read_byte_from_end(buf);
            window |= b << (available as! u32);
            available += EC_SYM_BITS;
            if available > EC_WINDOW_SIZE - EC_SYM_BITS {
                break;
            }
        }
    }
    let one:  u32 = 1;
    let mask: u32 = (one << bits) - 1;
    let ret:  u32 = window & mask;
    window >>= bits;
    available -= bits as! i32;
    dec.end_window = window;
    dec.nend_bits = available;
    dec.nbits_total += bits as! i32;
    return ret;
}

// Decodes `bits` raw unsigned bits packed backwards from the end of the packet.
fn ec_dec_bits(dec: OpusRangeDec&, buf: const u8[:], bits: u32) -> u32 {
    if bits == 0 {
        return 0;
    }
    if bits > 25 {
        let lo = ec_dec_bits_small(dec, buf, 16);
        let rem_bits = min(bits - 16, 16);
        let hi = ec_dec_bits_small(dec, buf, rem_bits);
        return lo | (hi << 16);
    }
    return ec_dec_bits_small(dec, buf, bits);
}

// Decodes a uniformly distributed unsigned integer in `[0, ft)`.
fn ec_dec_uint(dec: OpusRangeDec&, buf: const u8[:], ft_in: u32) -> u32 {
    guard ft_in > 1 else { return 0; }
    let ft_m1: u32 = ft_in - 1;
    var ftb: i32 = ec_ilog(ft_m1);
    if ftb > EC_UINT_BITS {
        ftb -= EC_UINT_BITS;
        let ft: u32 = (ft_m1 >> (ftb as! u32)) + 1;
        let s:  u32 = dec.ec_decode(ft);
        dec.ec_update(buf, s, s + 1, ft);
        let t: u32 = (s << (ftb as! u32)) | dec.ec_dec_bits(buf, ftb as! u32);
        if t <= ft_m1 {
            return t;
        }
        dec.error = true;
        return ft_m1;
    } else {
        let s: u32 = dec.ec_decode(ft_in);
        dec.ec_update(buf, s, s + 1, ft_in);
        return s;
    }
}

// Returns the whole number of bits consumed so far (upper-bound, matching encoder).
inline fn ec_tell(dec: const OpusRangeDec&) -> i32 {
    return dec.nbits_total - ec_ilog(dec.rng);
}

// Returns the fractional number of bits consumed so far, scaled by `2^3` (1/8-bit units).
fn ec_tell_frac(dec: const OpusRangeDec&) -> u32 {
    let nbits: u32 = (dec.nbits_total as! u32) << EC_BITRES;
    let l:     i32 = ec_ilog(dec.rng);
    if l < 16 {
        return nbits;
    }
    let r: u32 = dec.rng >> ((l - 16) as! u32);
    var b: u32 = (r >> 12) - 8;
    if b < 8 && r > EC_TELL_FRAC_CORR[b] {
        b += 1;
    }
    let l_frac: u32 = ((l as! u32) << EC_BITRES) + b;
    return nbits - l_frac;
}

// Returns the number of bytes read from the forward range-coded stream so far.
inline fn ec_range_bytes(dec: const OpusRangeDec&) -> i64 {
    return dec.byte_pos;
}
