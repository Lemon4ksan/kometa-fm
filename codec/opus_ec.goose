// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose RFC 6716 Section 4.1 Opus arithmetic range decoder.
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, bit-exact with RFC 6716.
namespace kometa_codec;

import std;
import .opus_tables;

const EC_SYM_BITS:    i32 = 8;
const EC_SYM_MAX:     u32 = 255;
const EC_CODE_BITS:   i32 = 32;
const EC_CODE_TOP:    u32 = 0x80000000;
const EC_CODE_BOT:    u32 = 0x00800000;
const EC_CODE_EXTRA:  i32 = 7;
const EC_WINDOW_SIZE: i32 = 64;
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
    end_window:   u64  = 0,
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

// Slow byte-shift path extracted out of `inline fn ec_dec_normalize` to keep callers compact in L1 I-cache.
fn ec_dec_normalize_slow(dec: OpusRangeDec&, buf: const u8[:]) {
    var rng = dec.rng;
    var val = dec.val;
    var rem = dec.rem;
    var pos = dec.byte_pos;
    var nbits = dec.nbits_total;
    let blen = dec.buf_len;
    let slen = buf.len;
    while rng <= EC_CODE_BOT {
        nbits += EC_SYM_BITS;
        rng <<= 8;
        var sym: i32 = rem;
        if pos >= 0 && pos < blen && pos < slen {
            rem = buf[pos];
            pos += 1;
        } else {
            rem = 0;
        }
        sym = ((sym << 8) | rem) >> 1;
        let inv_sym: u32 = ((sym as! u32) & EC_SYM_MAX) ^ EC_SYM_MAX;
        val = ((val << 8) + inv_sym) & (EC_CODE_TOP - 1);
    }
    dec.rng = rng;
    dec.val = val;
    dec.rem = rem;
    dec.byte_pos = pos;
    dec.nbits_total = nbits;
}

// Renormalizes `rng` and `val` whenever `rng <= EC_CODE_BOT` by shifting in bytes.
inline fn ec_dec_normalize(dec: OpusRangeDec&, buf: const u8[:]) {
    if dec.rng > EC_CODE_BOT {
        return;
    }
    dec.ec_dec_normalize_slow(buf);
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
inline fn ec_decode(dec: OpusRangeDec&, ft: u32) -> u32 {
    guard ft > 0 else { return 0; }
    dec.ext = dec.rng / ft;
    guard dec.ext > 0 else { return 0; }
    let s: u32 = dec.val / dec.ext;
    let m: u32 = if s + 1 < ft { s + 1 } else { ft };
    return ft - m;
}

// Fast exact `ec_decode` for `2 <= ft <= 256` (always holds in `ec_dec_uint`) using `CELT_SUDIV_MUL`,
// eliminating the first 32-bit unsigned division without fallback code bloat.
inline fn ec_decode_u8(dec: OpusRangeDec&, ft: u32) -> u32 {
    let r: u32 = dec.rng;
    var ext: u32 = 0;
    if ft >= 2 && ft <= 256 && r <= EC_CODE_TOP {
        let mul: u64 = CELT_SUDIV_MUL[ft];
        ext = ((r * mul) >> 32) as! u32;
        if ext * ft > r {
            ext -= 1;
        }
    } else if ft > 0 {
        ext = r / ft;
    }
    dec.ext = ext;
    guard ext > 0 else { return 0; }
    let s: u32 = dec.val / ext;
    let m: u32 = if s + 1 < ft { s + 1 } else { ft };
    return ft - m;
}

// Computes the cumulative frequency in `[0, 1 << bits)` using a power-of-two scale.
inline fn ec_decode_bin(dec: OpusRangeDec&, bits: u32) -> u32 {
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
inline fn ec_update(dec: OpusRangeDec&, buf: const u8[:], fl: u32, fh: u32, ft: u32) {
    let s: u32 = dec.ext * (ft - fh);
    dec.val -= s;
    dec.rng = if fl > 0 { dec.ext * (fh - fl) } else { dec.rng - s };
    dec.ec_dec_normalize(buf);
}

// Decodes a single binary flag where `P(1) = 2^(-logp)`.
inline fn ec_dec_bit_logp(dec: OpusRangeDec&, buf: const u8[:], logp: u32) -> i32 {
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
inline fn ec_dec_icdf(dec: OpusRangeDec&, buf: const u8[:], icdf: const u8[:], ftb: u32) -> i32 {
    guard icdf.len > 0 && ftb < 32 else { return 0; }
    var s: u32 = dec.rng;
    let d: u32 = dec.val;
    let r: u32 = s >> ftb;
    var t:   u32 = s;
    var ret: i64 = icdf.len;
    for &prob, idx in icdf {
        t = s;
        s = r * prob;
        if d >= s {
            ret = idx;
            break;
        }
    }
    if ret == icdf.len {
        t = s;
        s = 0;
    }
    dec.val = d - s;
    dec.rng = t - s;
    dec.ec_dec_normalize(buf);
    return ret as! i32;
}

// Decodes `bits` (`0 <= bits <= 32`) raw unsigned bits packed backwards from the end of the packet
// using a 64-bit refill window.
inline fn ec_dec_bits(dec: OpusRangeDec&, buf: const u8[:], bits: u32) -> u32 {
    if bits == 0 {
        return 0;
    }
    var window = dec.end_window;
    var available: i32 = dec.nend_bits;
    if (available as! u32) < bits {
        var epos = dec.end_byte_pos;
        let blen = dec.buf_len;
        let slen = buf.len;
        while available <= EC_WINDOW_SIZE - EC_SYM_BITS {
            var b: u8 = 0;
            if epos < blen {
                epos += 1;
                let idx = blen - epos;
                if idx >= 0 && idx < slen {
                    b = buf[idx];
                }
            }
            window |= (b as u64) << (available as! u32);
            available += EC_SYM_BITS;
        }
        dec.end_byte_pos = epos;
    }
    let mask: u64 = if bits >= 32 { 0xFFFFFFFF } else { ((1 as u64) << bits) - 1 };
    let ret:  u32 = (window & mask) as! u32;
    window >>= bits;
    available -= bits as! i32;
    dec.end_window = window;
    dec.nend_bits = available;
    dec.nbits_total += bits as! i32;
    return ret;
}

// Decodes a uniformly distributed unsigned integer in `[0, ft)`.
inline fn ec_dec_uint(dec: OpusRangeDec&, buf: const u8[:], ft_in: u32) -> u32 {
    guard ft_in > 1 else { return 0; }
    let ft_m1: u32 = ft_in - 1;
    var ftb: i32 = ec_ilog(ft_m1);
    if ftb > EC_UINT_BITS {
        ftb -= EC_UINT_BITS;
        let ft:    u32 = (ft_m1 >> (ftb as! u32)) + 1;
        let s:     u32 = dec.ec_decode_u8(ft);
        let rem_s: u32 = dec.ext * (ft - s - 1);
        dec.val -= rem_s;
        dec.rng = if s > 0 { dec.ext } else { dec.rng - rem_s };
        dec.ec_dec_normalize(buf);
        let t: u32 = (s << (ftb as! u32)) | dec.ec_dec_bits(buf, ftb as! u32);
        if t <= ft_m1 {
            return t;
        }
        dec.error = true;
        return ft_m1;
    } else {
        let s:     u32 = dec.ec_decode_u8(ft_in);
        let rem_s: u32 = dec.ext * (ft_in - s - 1);
        dec.val -= rem_s;
        dec.rng = if s > 0 { dec.ext } else { dec.rng - rem_s };
        dec.ec_dec_normalize(buf);
        return s;
    }
}

// Returns the whole number of bits consumed so far (upper-bound, matching encoder).
inline fn ec_tell(dec: const OpusRangeDec&) -> i32 {
    return dec.nbits_total - ec_ilog(dec.rng);
}

// Returns the fractional number of bits consumed so far, scaled by `2^3` (1/8-bit units).
inline fn ec_tell_frac(dec: const OpusRangeDec&) -> u32 {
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
